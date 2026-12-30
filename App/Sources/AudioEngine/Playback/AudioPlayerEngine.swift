@preconcurrency import AVFoundation
import Core
import Foundation
import Observation
import RemoteProviders
@preconcurrency import SFBAudioEngine
import UIKit

/// High-level playback state of `AudioPlayerEngine`.
public enum PlaybackState: Sendable, Equatable {
    case idle
    case loading
    case playing
    case paused
    case buffering
    case casted
    case error(String)
}

/// Bridges `BufferedRemoteInputSource` into `SFBAudioEngine.InputSource` for lossless decoding
/// of FLAC, ALAC, WAV, AIFF, MP3, AAC, Opus, and Ogg Vorbis streams.
/// Note: Methods are invoked on a background decode thread, never on the Core Audio render thread.
final class SFBRemoteInputSource: InputSource, @unchecked Sendable {
    private let remoteSource: BufferedRemoteInputSource
    private var opened = false

    init(remoteSource: BufferedRemoteInputSource) {
        self.remoteSource = remoteSource
        super.init()
    }

    override var isOpen: Bool {
        opened
    }

    override var supportsSeeking: Bool {
        true
    }

    override func open() throws {
        if opened { return }
        let semaphore = DispatchSemaphore(value: 0)
        var openError: Error?
        Task.detached(priority: .userInitiated) { [remoteSource] in
            do {
                try await remoteSource.open()
            } catch {
                openError = error
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let openError {
            throw openError
        }
        opened = true
    }

    override func close() throws {
        remoteSource.close()
        opened = false
    }

    override func __readBytes(_ buffer: UnsafeMutableRawPointer, length: Int, bytesRead: UnsafeMutablePointer<Int>) throws {
        guard length > 0 else {
            bytesRead.pointee = 0
            return
        }

        let immediate = remoteSource.read(into: buffer, count: length)
        if immediate > 0 {
            bytesRead.pointee = immediate
            return
        }

        if remoteSource.isAtEOF {
            bytesRead.pointee = 0
            return
        }

        let semaphore = DispatchSemaphore(value: 0)
        var asyncData = Data()
        var readError: Error?
        Task.detached(priority: .userInitiated) { [remoteSource] in
            do {
                asyncData = try await remoteSource.readAsync(count: length)
            } catch {
                readError = error
            }
            semaphore.signal()
        }
        semaphore.wait()

        if let readError {
            throw readError
        }
        if !asyncData.isEmpty {
            asyncData.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: asyncData.count)
        }
        bytesRead.pointee = asyncData.count
    }

    override var atEOF: Bool {
        remoteSource.isAtEOF
    }

    override func seek(toOffset offset: Int) throws {
        let semaphore = DispatchSemaphore(value: 0)
        var seekError: Error?
        let targetOffset = Int64(offset)
        Task.detached(priority: .userInitiated) { [remoteSource] in
            do {
                try await remoteSource.seek(toOffset: targetOffset)
            } catch {
                seekError = error
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let seekError {
            throw seekError
        }
    }

    override func __getOffset(_ offset: UnsafeMutablePointer<Int>) throws {
        offset.pointee = Int(remoteSource.currentOffset)
    }

    override func __getLength(_ length: UnsafeMutablePointer<Int>) throws {
        length.pointee = Int(remoteSource.totalLength)
    }
}

/// Primary lossless audio playback engine using `AVAudioEngine` + `SFBAudioEngine`,
/// supporting true gapless transitions, 10-band EQ, ReplayGain, Lock Screen/AirPlay 2,
/// and Chromecast handoff hooks.
@MainActor
@Observable
public final class AudioPlayerEngine {
    public let queue: PlaybackQueue
    public let equalizer: EqualizerProcessor
    public let sessionCoordinator: AudioSessionCoordinator
    public let nowPlayingBridge: NowPlayingBridge
    public let gaplessScheduler: GaplessScheduler

    public var replayGainConfig: ReplayGainConfiguration {
        didSet { applyReplayGainToMixer() }
    }

    public private(set) var playbackState: PlaybackState = .idle
    public private(set) var currentTrack: Track?
    public private(set) var elapsedTime: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public private(set) var activeReplayGain: ReplayGainResult = .unity
    public private(set) var isCastActive: Bool = false

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let replayGainMixer = AVAudioMixerNode()

    private let offlineCacheManager: OfflineCacheManager?
    private let providerResolver: @Sendable (UUID) async -> (any RemoteMediaProvider)?

    private var activeInputSource: BufferedRemoteInputSource?
    private var decodeTask: Task<Void, Never>?
    private var progressTimer: Task<Void, Never>?
    private var currentSampleRate: Double = 44_100
    private var seekOffsetSeconds: TimeInterval = 0
    private var isEngineConfigured = false

    public init(
        queue: PlaybackQueue = PlaybackQueue(),
        equalizer: EqualizerProcessor = EqualizerProcessor(),
        sessionCoordinator: AudioSessionCoordinator = AudioSessionCoordinator(),
        nowPlayingBridge: NowPlayingBridge = NowPlayingBridge(),
        gaplessScheduler: GaplessScheduler = GaplessScheduler(),
        replayGainConfig: ReplayGainConfiguration = ReplayGainConfiguration(),
        offlineCacheManager: OfflineCacheManager? = nil,
        providerResolver: @escaping @Sendable (UUID) async -> (any RemoteMediaProvider)?
    ) {
        self.queue = queue
        self.equalizer = equalizer
        self.sessionCoordinator = sessionCoordinator
        self.nowPlayingBridge = nowPlayingBridge
        self.gaplessScheduler = gaplessScheduler
        self.replayGainConfig = replayGainConfig
        self.offlineCacheManager = offlineCacheManager
        self.providerResolver = providerResolver

        configureAudioGraph()
        wireSystemCallbacks()
    }

    // MARK: - Playback Controls

    /// Starts playing the current item in `queue`, or loads `tracks` starting at `startIndex`.
    public func play(tracks: [Track]? = nil, startIndex: Int = 0) async {
        if let tracks {
            queue.setQueue(tracks, startIndex: startIndex)
        }
        guard let item = queue.currentItem else {
            stop()
            return
        }
        await loadAndPlay(item: item)
    }

    public func pause() {
        guard playbackState == .playing || playbackState == .buffering else { return }
        playerNode.pause()
        playbackState = .paused
        syncNowPlaying(rate: 0.0)
    }

    public func resume() {
        guard !isCastActive else { return }
        guard currentTrack != nil else { return }
        do {
            try sessionCoordinator.activate()
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            playerNode.play()
            playbackState = .playing
            syncNowPlaying(rate: 1.0)
        } catch {
            playbackState = .error(error.localizedDescription)
        }
    }

    public func togglePlayPause() {
        switch playbackState {
        case .playing, .buffering:
            pause()
        case .paused:
            resume()
        case .idle, .error:
            Task { await play() }
        case .loading, .casted:
            break
        }
    }

    public func skipToNext() async {
        guard let next = queue.advanceToNext(forAutoAdvance: false) else {
            stop()
            return
        }
        await loadAndPlay(item: next)
    }

    public func skipToPrevious() async {
        if elapsedTime > 3.0 {
            await seek(to: 0)
            return
        }
        guard let prev = queue.moveToPrevious() else { return }
        await loadAndPlay(item: prev)
    }

    public func seek(to time: TimeInterval) async {
        guard let item = queue.currentItem, let inputSource = activeInputSource else { return }
        let clampedTime = max(0, min(time, duration > 0 ? duration : time))
        seekOffsetSeconds = clampedTime
        elapsedTime = clampedTime

        decodeTask?.cancel()
        playerNode.stop()

        do {
            let sfbSource = SFBRemoteInputSource(remoteSource: inputSource)
            let decoder = try AudioDecoder(inputSource: sfbSource)
            let targetFrame = AVAudioFramePosition(clampedTime * decoder.processingFormat.sampleRate)
            if decoder.supportsSeeking {
                try decoder.seek(toFrame: targetFrame)
            }
            startDecodeLoop(decoder: decoder, startFrameTime: clampedTime, itemID: item.id)
            if playbackState == .playing {
                playerNode.play()
            }
            syncNowPlaying(rate: playbackState == .playing ? 1.0 : 0.0)
        } catch {
            playbackState = .error(error.localizedDescription)
        }
    }

    public func stop() {
        decodeTask?.cancel()
        decodeTask = nil
        progressTimer?.cancel()
        progressTimer = nil
        playerNode.stop()
        gaplessScheduler.invalidatePrepared()
        activeInputSource?.close()
        activeInputSource = nil
        currentTrack = nil
        elapsedTime = 0
        duration = 0
        playbackState = .idle
        nowPlayingBridge.updateNowPlaying(track: nil, elapsedTime: 0, duration: 0, playbackRate: 0)
    }

    // MARK: - Chromecast Handoff Hooks

    /// Pauses local audio engine when a Chromecast session connects so playback continues on Cast.
    public func handleCastDidConnect() {
        isCastActive = true
        if playbackState == .playing || playbackState == .buffering {
            playerNode.pause()
        }
        playbackState = .casted
        syncNowPlaying(rate: 0.0)
    }

    /// Resumes local playback at `position` (if provided) when a Chromecast session disconnects.
    public func handleCastDidDisconnect(resumeAt position: TimeInterval?) async {
        isCastActive = false
        guard currentTrack != nil else {
            playbackState = .idle
            return
        }
        if let position {
            await seek(to: position)
        }
        resume()
    }

    // MARK: - Internal Engine & Decoding

    private func configureAudioGraph() {
        guard !isEngineConfigured else { return }
        audioEngine.attach(playerNode)
        audioEngine.attach(equalizer.audioUnit)
        audioEngine.attach(replayGainMixer)

        audioEngine.connect(playerNode, to: equalizer.audioUnit, format: nil)
        audioEngine.connect(equalizer.audioUnit, to: replayGainMixer, format: nil)
        audioEngine.connect(replayGainMixer, to: audioEngine.mainMixerNode, format: nil)
        isEngineConfigured = true
    }

    private func wireSystemCallbacks() {
        sessionCoordinator.onRouteDisconnected = { [weak self] in
            self?.pause()
        }
        sessionCoordinator.onInterruptionBegan = { [weak self] in
            self?.pause()
        }
        sessionCoordinator.onInterruptionEnded = { [weak self] shouldResume in
            if shouldResume {
                self?.resume()
            }
        }

        nowPlayingBridge.onPlay = { [weak self] in self?.resume() }
        nowPlayingBridge.onPause = { [weak self] in self?.pause() }
        nowPlayingBridge.onTogglePlayPause = { [weak self] in self?.togglePlayPause() }
        nowPlayingBridge.onNextTrack = { [weak self] in
            Task { @MainActor [weak self] in await self?.skipToNext() }
        }
        nowPlayingBridge.onPreviousTrack = { [weak self] in
            Task { @MainActor [weak self] in await self?.skipToPrevious() }
        }
        nowPlayingBridge.onSeek = { [weak self] target in
            Task { @MainActor [weak self] in await self?.seek(to: target) }
        }
        nowPlayingBridge.registerRemoteCommands()
    }

    private func loadAndPlay(item: QueueItem) async {
        decodeTask?.cancel()
        playerNode.stop()
        activeInputSource?.close()
        activeInputSource = nil

        currentTrack = item.track
        elapsedTime = 0
        seekOffsetSeconds = 0
        duration = item.track.duration
        playbackState = .loading
        applyReplayGainToMixer()

        do {
            try sessionCoordinator.activate()

            let inputSource: BufferedRemoteInputSource
            if let prebuffered = gaplessScheduler.consumePreparedSource(for: item.id) {
                inputSource = prebuffered
            } else {
                guard let provider = await providerResolver(item.track.serverID) else {
                    playbackState = .error("Remote server unavailable for track.")
                    return
                }
                let source = BufferedRemoteInputSource(
                    track: item.track,
                    provider: provider,
                    offlineCacheManager: offlineCacheManager
                )
                try await source.open()
                inputSource = source
            }

            activeInputSource = inputSource

            let sfbSource = SFBRemoteInputSource(remoteSource: inputSource)
            let decoder = try AudioDecoder(inputSource: sfbSource)
            currentSampleRate = decoder.processingFormat.sampleRate
            if decoder.frameLength > 0 && currentSampleRate > 0 {
                duration = Double(decoder.frameLength) / currentSampleRate
            }

            if !audioEngine.isRunning {
                try audioEngine.start()
            }

            startDecodeLoop(decoder: decoder, startFrameTime: 0, itemID: item.id)
            if !isCastActive {
                playerNode.play()
                playbackState = .playing
                syncNowPlaying(rate: 1.0)
            } else {
                playbackState = .casted
            }
            startProgressMonitor()
        } catch {
            playbackState = .error(error.localizedDescription)
        }
    }

    private func startDecodeLoop(decoder: AudioDecoder, startFrameTime: TimeInterval, itemID: UUID) {
        decodeTask?.cancel()
        let format = decoder.processingFormat
        let frameCapacity: AVAudioFrameCount = 8192
        let playerNode = self.playerNode

        decodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            let maxInFlight = 4
            let inFlightSemaphore = DispatchSemaphore(value: maxInFlight)

            while !Task.isCancelled {
                inFlightSemaphore.wait()
                if Task.isCancelled {
                    inFlightSemaphore.signal()
                    break
                }

                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
                    inFlightSemaphore.signal()
                    break
                }
                do {
                    try decoder.decode(into: buffer)
                } catch {
                    inFlightSemaphore.signal()
                    break
                }
                if buffer.frameLength == 0 {
                    inFlightSemaphore.signal()
                    break
                }

                playerNode.scheduleBuffer(buffer) {
                    inFlightSemaphore.signal()
                }
            }

            // Wait for already-scheduled buffers of this track to finish before advancing.
            if !Task.isCancelled {
                for _ in 0..<maxInFlight {
                    inFlightSemaphore.wait()
                }
                await self?.handleTrackDecodeCompleted(for: itemID)
            }
        }
    }

    private func handleTrackDecodeCompleted(for itemID: UUID) async {
        guard queue.currentItem?.id == itemID else { return }
        guard let nextItem = queue.advanceToNext(forAutoAdvance: true) else {
            stop()
            return
        }
        await loadAndPlay(item: nextItem)
    }

    private func startProgressMonitor() {
        progressTimer?.cancel()
        progressTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                if self.playbackState == .playing,
                   let nodeTime = self.playerNode.lastRenderTime,
                   let playerTime = self.playerNode.playerTime(forNodeTime: nodeTime) {
                    let current = self.seekOffsetSeconds + (Double(playerTime.sampleTime) / max(1, playerTime.sampleRate))
                    self.elapsedTime = max(0, current)
                    self.gaplessScheduler.evaluatePrebuffer(
                        elapsed: self.elapsedTime,
                        duration: self.duration,
                        queue: self.queue,
                        providerResolver: self.providerResolver,
                        offlineCacheManager: self.offlineCacheManager
                    )
                    self.syncNowPlaying(rate: 1.0)
                }
            }
        }
    }

    private func applyReplayGainToMixer() {
        guard let track = currentTrack else {
            activeReplayGain = .unity
            replayGainMixer.outputVolume = 1.0
            return
        }
        let result = ReplayGainProcessor.computeGain(
            for: track,
            configuration: replayGainConfig
        )
        activeReplayGain = result
        replayGainMixer.outputVolume = result.linearGain
    }

    private func syncNowPlaying(rate: Double) {
        nowPlayingBridge.updateNowPlaying(
            track: currentTrack,
            elapsedTime: elapsedTime,
            duration: duration,
            playbackRate: rate
        )
    }
}

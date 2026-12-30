@preconcurrency import AudioToolbox
@preconcurrency import AVFoundation
import Core
import Foundation
import Observation
import os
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

/// Unified PCM decoder abstraction supporting both local `SFBAudioEngine.AudioDecoder`
/// and remote `BufferedRemoteInputSource` via `AudioToolbox` callbacks.
protocol PCMTrackDecoder: AnyObject, Sendable {
    var processingFormat: AVAudioFormat { get }
    var frameLength: AVAudioFramePosition { get }
    var supportsSeeking: Bool { get }
    func seek(toFrame frame: AVAudioFramePosition) throws
    func decode(into buffer: AVAudioPCMBuffer) throws
}

final class SFBLocalTrackDecoder: PCMTrackDecoder, @unchecked Sendable {
    private let decoder: AudioDecoder

    init(url: URL) throws {
        self.decoder = try AudioDecoder(url: url)
    }

    var processingFormat: AVAudioFormat { decoder.processingFormat }
    var frameLength: AVAudioFramePosition { decoder.length }
    var supportsSeeking: Bool { decoder.supportsSeeking }

    func seek(toFrame frame: AVAudioFramePosition) throws {
        try decoder.seek(to: frame)
    }

    func decode(into buffer: AVAudioPCMBuffer) throws {
        try decoder.decode(into: buffer)
    }
}

final class RemoteStreamTrackDecoder: PCMTrackDecoder, @unchecked Sendable {
    private let remoteSource: BufferedRemoteInputSource
    private var audioFileID: AudioFileID?
    private var extAudioFile: ExtAudioFileRef?
    private let clientBox: UnsafeMutableRawPointer
    public let processingFormat: AVAudioFormat
    public let frameLength: AVAudioFramePosition
    public let supportsSeeking: Bool = true

    init(remoteSource: BufferedRemoteInputSource) throws {
        self.remoteSource = remoteSource
        self.clientBox = Unmanaged.passRetained(remoteSource).toOpaque()

        var afID: AudioFileID?
        let openStatus = AudioFileOpenWithCallbacks(
            clientBox,
            { clientData, position, requestCount, buffer, actualCount in
                let source = Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientData).takeUnretainedValue()
                if position != source.currentOffset {
                    let semaphore = DispatchSemaphore(value: 0)
                    Task.detached(priority: .userInitiated) {
                        try? await source.seek(toOffset: position)
                        semaphore.signal()
                    }
                    semaphore.wait()
                }
                let immediate = source.read(into: buffer, count: Int(requestCount))
                if immediate > 0 {
                    actualCount.pointee = UInt32(immediate)
                    return noErr
                }
                if source.isAtEOF {
                    actualCount.pointee = 0
                    return kAudioFileEndOfFileError
                }
                let semaphore = DispatchSemaphore(value: 0)
                let dataBox = OSAllocatedUnfairLock(initialState: Data())
                Task.detached(priority: .userInitiated) {
                    let fetched = (try? await source.readAsync(count: Int(requestCount))) ?? Data()
                    dataBox.withLock { $0 = fetched }
                    semaphore.signal()
                }
                semaphore.wait()
                let data = dataBox.withLock { $0 }
                if !data.isEmpty {
                    data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
                    actualCount.pointee = UInt32(data.count)
                    return noErr
                }
                actualCount.pointee = 0
                return source.isAtEOF ? kAudioFileEndOfFileError : kAudioFileUnspecifiedError
            },
            nil,
            { clientData in
                let source = Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientData).takeUnretainedValue()
                return source.totalLength
            },
            nil,
            0,
            &afID
        )

        guard openStatus == noErr, let afID else {
            Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientBox).release()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(openStatus))
        }
        self.audioFileID = afID

        var extRef: ExtAudioFileRef?
        let wrapStatus = ExtAudioFileWrapAudioFileID(afID, false, &extRef)
        guard wrapStatus == noErr, let extRef else {
            AudioFileClose(afID)
            Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientBox).release()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(wrapStatus))
        }
        self.extAudioFile = extRef

        var fileFormat = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        ExtAudioFileGetProperty(extRef, kExtAudioFileProperty_FileDataFormat, &propSize, &fileFormat)

        let sampleRate = fileFormat.mSampleRate > 0 ? fileFormat.mSampleRate : 44_100
        let channels = max(1, AVAudioChannelCount(fileFormat.mChannelsPerFrame))
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            ExtAudioFileDispose(extRef)
            AudioFileClose(afID)
            Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientBox).release()
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioFormatUnsupportedDataFormatError))
        }
        self.processingFormat = format

        var asbd = format.streamDescription.pointee
        ExtAudioFileSetProperty(extRef, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &asbd)

        var totalFrames: Int64 = 0
        var frameSize = UInt32(MemoryLayout<Int64>.size)
        ExtAudioFileGetProperty(extRef, kExtAudioFileProperty_FileLengthFrames, &frameSize, &totalFrames)
        self.frameLength = totalFrames
    }

    deinit {
        if let extAudioFile { ExtAudioFileDispose(extAudioFile) }
        if let audioFileID { AudioFileClose(audioFileID) }
        Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientBox).release()
    }

    func seek(toFrame frame: AVAudioFramePosition) throws {
        guard let extAudioFile else { return }
        let status = ExtAudioFileSeek(extAudioFile, frame)
        if status != noErr {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func decode(into buffer: AVAudioPCMBuffer) throws {
        guard let extAudioFile else { return }
        var framesToRead = buffer.frameCapacity
        let status = ExtAudioFileRead(extAudioFile, &framesToRead, buffer.mutableAudioBufferList)
        if status != noErr {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        buffer.frameLength = framesToRead
    }
}

final class DecodeCancelToken: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    var isCancelled: Bool { lock.withLock { $0 } }
    func cancel() { lock.withLock { $0 = true } }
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
            let decoder = try await makeDecoder(for: item.track, inputSource: inputSource)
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

            let decoder = try await makeDecoder(for: item.track, inputSource: inputSource)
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

    private var decodeCancelToken: DecodeCancelToken?
    private let decodeQueue = DispatchQueue(label: "com.symfonium.audio.decode", qos: .userInitiated)

    private func makeDecoder(for track: Track, inputSource: BufferedRemoteInputSource) async throws -> any PCMTrackDecoder {
        if let localURL = await offlineCacheManager?.cachedFileURL(for: track) {
            return try SFBLocalTrackDecoder(url: localURL)
        }
        return try RemoteStreamTrackDecoder(remoteSource: inputSource)
    }

    private func startDecodeLoop(decoder: any PCMTrackDecoder, startFrameTime: TimeInterval, itemID: UUID) {
        decodeCancelToken?.cancel()
        decodeTask?.cancel()
        let token = DecodeCancelToken()
        decodeCancelToken = token

        let format = decoder.processingFormat
        let frameCapacity: AVAudioFrameCount = 8192
        let playerNode = self.playerNode

        decodeQueue.async { [weak self] in
            let maxInFlight = 4
            let inFlightSemaphore = DispatchSemaphore(value: maxInFlight)

            while !token.isCancelled {
                inFlightSemaphore.wait()
                if token.isCancelled {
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

            if !token.isCancelled {
                for _ in 0..<maxInFlight {
                    inFlightSemaphore.wait()
                }
                Task { @MainActor [weak self] in
                    await self?.handleTrackDecodeCompleted(for: itemID)
                }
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

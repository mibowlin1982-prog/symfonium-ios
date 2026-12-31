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

    /// Maps a file extension or codec string to an `AudioFileTypeID` hint for `AudioFileOpenWithCallbacks`.
    static func fileTypeHint(filePath: String, audioFormat: String) -> AudioFileTypeID {
        let ext = (filePath as NSString).pathExtension.lowercased()
        let fmt = audioFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = ext.isEmpty ? fmt : ext
        switch key {
        case "flac":
            return kAudioFileFLACType
        case "mp3":
            return kAudioFileMP3Type
        case "m4a", "alac", "mp4", "m4b", "m4p":
            return kAudioFileM4AType
        case "aac":
            return kAudioFileAAC_ADTSType
        case "wav", "wave":
            return kAudioFileWAVEType
        case "aiff", "aif":
            return kAudioFileAIFFType
        case "aifc":
            return kAudioFileAIFCType
        case "caf":
            return kAudioFileCAFType
        default:
            return 0
        }
    }

    init(remoteSource: BufferedRemoteInputSource, fileTypeHint: AudioFileTypeID = 0) throws {
        self.remoteSource = remoteSource
        self.clientBox = Unmanaged.passRetained(remoteSource).toOpaque()

        let readProc: AudioFile_ReadProc = { clientData, position, requestCount, buffer, actualCount in
            let source = Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientData).takeUnretainedValue()
            let total = source.totalLength
            if total > 0 && position >= total {
                actualCount.pointee = 0
                return kAudioFileEndOfFileError
            }
            let clampedRequest: Int
            if total > 0 {
                let remaining = total - position
                clampedRequest = Int(min(Int64(requestCount), remaining))
            } else {
                clampedRequest = Int(requestCount)
            }
            if clampedRequest <= 0 {
                actualCount.pointee = 0
                return kAudioFileEndOfFileError
            }

            if position != source.currentOffset {
                let semaphore = DispatchSemaphore(value: 0)
                Task.detached(priority: .userInitiated) {
                    try? await source.seek(toOffset: position)
                    semaphore.signal()
                }
                semaphore.wait()
            }
            let immediate = source.read(into: buffer, count: clampedRequest)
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
                let fetched = (try? await source.readAsync(count: clampedRequest)) ?? Data()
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
        }

        let getSizeProc: AudioFile_GetSizeProc = { clientData in
            let source = Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientData).takeUnretainedValue()
            return max(0, source.totalLength)
        }

        var afID: AudioFileID?
        var openStatus = AudioFileOpenWithCallbacks(
            clientBox,
            readProc,
            nil,
            getSizeProc,
            nil,
            fileTypeHint,
            &afID
        )

        // Retry without hint if hinted open failed (e.g. mislabeled container extension).
        if openStatus != noErr && fileTypeHint != 0 {
            let sem = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                try? await remoteSource.seek(toOffset: 0)
                sem.signal()
            }
            sem.wait()
            openStatus = AudioFileOpenWithCallbacks(
                clientBox,
                readProc,
                nil,
                getSizeProc,
                nil,
                0,
                &afID
            )
        }

        guard openStatus == noErr, let afID else {
            Unmanaged<BufferedRemoteInputSource>.fromOpaque(clientBox).release()
            if let lastError = remoteSource.lastError {
                throw lastError
            }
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
    public private(set) var bufferProgress: Double = 0
    public private(set) var playbackRate: Float = 1.0
    public private(set) var activeReplayGain: ReplayGainResult = .unity
    public private(set) var isCastActive: Bool = false

    /// Called whenever `currentTrack` changes (including auto-advance / next / previous / stop).
    public var onTrackChanged: (@MainActor (Track?) -> Void)?

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitchNode = AVAudioUnitTimePitch()
    private let replayGainMixer = AVAudioMixerNode()

    private let offlineCacheManager: OfflineCacheManager?
    private let providerResolver: @Sendable (UUID) async -> (any RemoteMediaProvider)?

    private var activeInputSource: BufferedRemoteInputSource?
    private var activeDecoder: (any PCMTrackDecoder)?
    private var activeArtworkImage: UIImage?
    private var connectedFormat: AVAudioFormat?
    private var loadGeneration: UInt64 = 0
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
            syncNowPlaying(rate: Double(playbackRate))
        } catch {
            playbackState = .error(error.localizedDescription)
        }
    }

    /// Sets real-time playback speed (clamped to `0.5x...2.0x`) via `AVAudioUnitTimePitch`.
    public func setPlaybackRate(_ rate: Float) {
        let clamped = min(max(rate, 0.5), 2.0)
        playbackRate = clamped
        timePitchNode.rate = clamped
        if playbackState == .playing {
            syncNowPlaying(rate: Double(clamped))
        }
    }

    /// Sets the current track's Lock Screen / Control Center artwork image.
    public func setCurrentArtwork(_ image: UIImage?) {
        activeArtworkImage = image
        let effectiveRate: Double = playbackState == .playing ? Double(playbackRate) : 0.0
        syncNowPlaying(rate: effectiveRate)
    }

    /// Updates `currentTrack?.isFavorite` in memory after a DB write so player UI stays in sync.
    public func updateCurrentTrackFavorite(_ isFavorite: Bool, trackID: UUID) {
        guard var track = currentTrack, track.id == trackID else { return }
        track.isFavorite = isFavorite
        currentTrack = track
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

        decodeCancelToken?.cancel()
        decodeTask?.cancel()
        playerNode.stop()

        do {
            let decoder: any PCMTrackDecoder
            if let existing = activeDecoder {
                decoder = existing
            } else {
                try await inputSource.seek(toOffset: 0)
                decoder = try await makeDecoder(for: item.track, inputSource: inputSource)
                activeDecoder = decoder
            }
            let targetFrame = AVAudioFramePosition(clampedTime * decoder.processingFormat.sampleRate)
            if decoder.supportsSeeking {
                try decoder.seek(toFrame: targetFrame)
            }
            startDecodeLoop(decoder: decoder, startFrameTime: clampedTime, itemID: item.id)
            if playbackState == .playing {
                if !audioEngine.isRunning {
                    try audioEngine.start()
                }
                playerNode.play()
            }
            syncNowPlaying(rate: playbackState == .playing ? Double(playbackRate) : 0.0)
        } catch {
            playbackState = .error(error.localizedDescription)
        }
    }

    public func stop() {
        loadGeneration &+= 1
        decodeCancelToken?.cancel()
        decodeTask?.cancel()
        decodeTask = nil
        progressTimer?.cancel()
        progressTimer = nil
        playerNode.stop()
        gaplessScheduler.invalidatePrepared()
        activeDecoder = nil
        activeInputSource?.close()
        activeInputSource = nil
        activeArtworkImage = nil
        currentTrack = nil
        elapsedTime = 0
        duration = 0
        bufferProgress = 0
        playbackState = .idle
        nowPlayingBridge.updateNowPlaying(track: nil, elapsedTime: 0, duration: 0, playbackRate: 0)
        onTrackChanged?(nil)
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
        timePitchNode.rate = playbackRate
        timePitchNode.pitch = 0.0
        audioEngine.attach(playerNode)
        audioEngine.attach(timePitchNode)
        audioEngine.attach(equalizer.audioUnit)
        audioEngine.attach(replayGainMixer)

        audioEngine.connect(playerNode, to: timePitchNode, format: nil)
        audioEngine.connect(timePitchNode, to: equalizer.audioUnit, format: nil)
        audioEngine.connect(equalizer.audioUnit, to: replayGainMixer, format: nil)
        audioEngine.connect(replayGainMixer, to: audioEngine.mainMixerNode, format: nil)
        isEngineConfigured = true
    }

    /// Reconnects `playerNode -> timePitchNode` when the decoded PCM format changes
    /// (e.g. 44.1kHz stereo -> 96kHz stereo) so AVAudioEngine never mismatches sample rates or crashes.
    private func ensureConnectedFormat(_ format: AVAudioFormat) {
        if let connected = connectedFormat,
           connected.sampleRate == format.sampleRate,
           connected.channelCount == format.channelCount,
           connected.commonFormat == format.commonFormat,
           connected.isInterleaved == format.isInterleaved {
            return
        }
        let wasRunning = audioEngine.isRunning
        if wasRunning {
            audioEngine.stop()
        }
        audioEngine.disconnectNodeInput(timePitchNode)
        audioEngine.disconnectNodeInput(equalizer.audioUnit)
        audioEngine.connect(playerNode, to: timePitchNode, format: format)
        audioEngine.connect(timePitchNode, to: equalizer.audioUnit, format: format)
        connectedFormat = format
        audioEngine.prepare()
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
        loadGeneration &+= 1
        let myGeneration = loadGeneration

        decodeCancelToken?.cancel()
        decodeTask?.cancel()
        playerNode.stop()
        activeDecoder = nil
        activeInputSource?.close()
        activeInputSource = nil

        currentTrack = item.track
        activeArtworkImage = nil
        elapsedTime = 0
        seekOffsetSeconds = 0
        bufferProgress = 0
        duration = item.track.duration
        playbackState = .loading
        applyReplayGainToMixer()
        onTrackChanged?(item.track)

        do {
            try sessionCoordinator.activate()

            let inputSource: BufferedRemoteInputSource
            if let prebuffered = gaplessScheduler.consumePreparedSource(for: item.id) {
                inputSource = prebuffered
            } else {
                guard let provider = await providerResolver(item.track.serverID) else {
                    if loadGeneration == myGeneration {
                        playbackState = .error("無法連線到媒體伺服器，請檢查設定。")
                    }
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

            guard loadGeneration == myGeneration else {
                inputSource.close()
                return
            }
            activeInputSource = inputSource

            let decoder = try await makeDecoder(for: item.track, inputSource: inputSource)
            guard loadGeneration == myGeneration else {
                return
            }
            activeDecoder = decoder
            currentSampleRate = decoder.processingFormat.sampleRate
            if decoder.frameLength > 0 && currentSampleRate > 0 {
                duration = Double(decoder.frameLength) / currentSampleRate
            }

            ensureConnectedFormat(decoder.processingFormat)
            if !audioEngine.isRunning {
                try audioEngine.start()
            }

            startDecodeLoop(decoder: decoder, startFrameTime: 0, itemID: item.id)
            if !isCastActive {
                playerNode.play()
                playbackState = .playing
                syncNowPlaying(rate: Double(playbackRate))
            } else {
                playbackState = .casted
            }
            startProgressMonitor()
        } catch {
            if loadGeneration == myGeneration {
                let message = activeInputSource?.lastError?.localizedDescription ?? error.localizedDescription
                playbackState = .error(message)
            }
        }
    }

    private var decodeCancelToken: DecodeCancelToken?
    private let decodeQueue = DispatchQueue(label: "com.symfonium.audio.decode", qos: .userInitiated)

    private func makeDecoder(for track: Track, inputSource: BufferedRemoteInputSource) async throws -> any PCMTrackDecoder {
        if let localURL = await offlineCacheManager?.cachedFileURL(for: track) {
            return try await Task.detached(priority: .userInitiated) {
                try SFBLocalTrackDecoder(url: localURL)
            }.value
        }
        let hint = RemoteStreamTrackDecoder.fileTypeHint(
            filePath: track.filePath,
            audioFormat: track.audioFormat
        )
        return try await Task.detached(priority: .userInitiated) {
            try RemoteStreamTrackDecoder(remoteSource: inputSource, fileTypeHint: hint)
        }.value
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
                if let source = self.activeInputSource, source.totalLength > 0 {
                    let bufferedEnd = source.currentOffset + Int64(source.bufferedBytes)
                    self.bufferProgress = min(1.0, max(0.0, Double(bufferedEnd) / Double(source.totalLength)))
                }
                if self.playbackState == .playing,
                   let nodeTime = self.playerNode.lastRenderTime,
                   let playerTime = self.playerNode.playerTime(forNodeTime: nodeTime),
                   playerTime.sampleTime >= 0 {
                    let current = self.seekOffsetSeconds + (Double(playerTime.sampleTime) / max(1, playerTime.sampleRate))
                    self.elapsedTime = max(0, current)
                    self.gaplessScheduler.evaluatePrebuffer(
                        elapsed: self.elapsedTime,
                        duration: self.duration,
                        queue: self.queue,
                        providerResolver: self.providerResolver,
                        offlineCacheManager: self.offlineCacheManager
                    )
                    self.syncNowPlaying(rate: Double(self.playbackRate))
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
            playbackRate: rate,
            artworkImage: activeArtworkImage
        )
    }
}

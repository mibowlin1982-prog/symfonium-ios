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

/// Thread-safe one-shot wait helper immune to libdispatch semaphore deinit traps on timeout.
private final class BoundedSignal: @unchecked Sendable {
    private let condition = NSCondition()
    private var signaled = false

    func signal() {
        condition.lock()
        signaled = true
        condition.broadcast()
        condition.unlock()
    }

    @discardableResult
    func wait(timeoutSeconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        condition.lock()
        defer { condition.unlock() }
        while !signaled {
            if !condition.wait(until: deadline) {
                return signaled
            }
        }
        return true
    }
}

/// Thread-safe bounded counter for in-flight `AVAudioPlayerNode` buffers (immune to semaphore traps).
private final class InFlightBufferGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var inFlight = 0
    private let limit: Int

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func waitForSlot(isCancelled: () -> Bool) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while inFlight >= limit {
            if isCancelled() { return false }
            _ = condition.wait(until: Date().addingTimeInterval(0.15))
        }
        if isCancelled() { return false }
        inFlight += 1
        return true
    }

    func releaseSlot() {
        condition.lock()
        inFlight = max(0, inFlight - 1)
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilDrained(timeoutSeconds: TimeInterval = 3.0) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        condition.lock()
        defer { condition.unlock() }
        while inFlight > 0 {
            if !condition.wait(until: deadline) {
                break
            }
        }
    }
}

/// Unified PCM decoder abstraction outputting a canonical `AVAudioFormat`
/// so `AVAudioEngine` never needs to disconnect/reconnect nodes across tracks.
protocol PCMTrackDecoder: AnyObject, Sendable {
    var outputFormat: AVAudioFormat { get }
    var sourceSampleRate: Double { get }
    var durationSeconds: TimeInterval { get }
    var supportsSeeking: Bool { get }
    func seek(toSeconds seconds: TimeInterval) throws
    func decode(into buffer: AVAudioPCMBuffer) throws
}

private func formatOSStatus(_ status: OSStatus) -> String {
    let u = UInt32(bitPattern: status)
    let bytes: [UInt8] = [
        UInt8((u >> 24) & 0xff),
        UInt8((u >> 16) & 0xff),
        UInt8((u >> 8) & 0xff),
        UInt8(u & 0xff)
    ]
    let isPrintable = bytes.allSatisfy { $0 >= 32 && $0 <= 126 }
    if isPrintable, let fourCC = String(bytes: bytes, encoding: .ascii) {
        return "\(status) ('\(fourCC)')"
    }
    return "\(status)"
}

final class SFBLocalTrackDecoder: PCMTrackDecoder, @unchecked Sendable {
    private let decoder: AudioDecoder
    private let converter: AVAudioConverter?
    private let sourceFormat: AVAudioFormat
    public let outputFormat: AVAudioFormat
    public let sourceSampleRate: Double
    public let durationSeconds: TimeInterval

    init(url: URL, canonicalFormat: AVAudioFormat) throws {
        let decoder = try AudioDecoder(url: url)
        self.decoder = decoder
        self.sourceFormat = decoder.processingFormat
        self.outputFormat = canonicalFormat
        self.sourceSampleRate = max(1, sourceFormat.sampleRate)
        self.durationSeconds = decoder.length > 0 ? Double(decoder.length) / self.sourceSampleRate : 0

        let needsConvert = sourceFormat.sampleRate != canonicalFormat.sampleRate
            || sourceFormat.channelCount != canonicalFormat.channelCount
            || sourceFormat.commonFormat != canonicalFormat.commonFormat
            || sourceFormat.isInterleaved != canonicalFormat.isInterleaved
        if needsConvert {
            guard let conv = AVAudioConverter(from: sourceFormat, to: canonicalFormat) else {
                AppLogger.shared.error("AudioEngine", "Failed to create AVAudioConverter from \(sourceFormat) to \(canonicalFormat)")
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioFormatUnsupportedDataFormatError))
            }
            self.converter = conv
        } else {
            self.converter = nil
        }
    }

    var supportsSeeking: Bool { decoder.supportsSeeking }

    func seek(toSeconds seconds: TimeInterval) throws {
        let targetFrame = AVAudioFramePosition(max(0, seconds) * sourceSampleRate)
        try decoder.seek(to: targetFrame)
        converter?.reset()
    }

    func decode(into buffer: AVAudioPCMBuffer) throws {
        guard let converter else {
            buffer.frameLength = buffer.frameCapacity
            try decoder.decode(into: buffer)
            return
        }
        let ratio = sourceFormat.sampleRate / max(1, outputFormat.sampleRate)
        let inputCapacity = max(512, AVAudioFrameCount(ceil(Double(buffer.frameCapacity) * ratio)) + 128)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputCapacity) else {
            buffer.frameLength = 0
            return
        }
        var conversionError: NSError?
        var reachedEOF = false
        let state = OSAllocatedUnfairLock(initialState: false)
        let status = converter.convert(to: buffer, error: &conversionError) { _, outStatus in
            let alreadySupplied = state.withLock { done -> Bool in
                if done { return true }
                done = true
                return false
            }
            if alreadySupplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            do {
                inputBuffer.frameLength = inputBuffer.frameCapacity
                try self.decoder.decode(into: inputBuffer)
            } catch {
                outStatus.pointee = .endOfStream
                reachedEOF = true
                return nil
            }
            if inputBuffer.frameLength == 0 {
                outStatus.pointee = .endOfStream
                reachedEOF = true
                return nil
            }
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if status == .error, let conversionError {
            throw conversionError
        }
        if reachedEOF && buffer.frameLength == 0 {
            buffer.frameLength = 0
        }
    }
}

/// Thread-safe context retained for the full lifetime of an `AudioFileID` / `ExtAudioFileRef`
/// callback session so `clientData` is never freed before `AudioFileClose`.
private final class RemoteReadContext: @unchecked Sendable {
    struct MutableState {
        var headCache = Data()
        var logCount = 0
    }

    let source: BufferedRemoteInputSource
    let headCacheLimit = 128 * 1024
    private let state = OSAllocatedUnfairLock(initialState: MutableState())

    init(source: BufferedRemoteInputSource) {
        self.source = source
    }

    func nextLogIndexIfAllowed(limit: Int = 16) -> Int? {
        state.withLock { s in
            guard s.logCount < limit else { return nil }
            s.logCount += 1
            return s.logCount
        }
    }

    func readFromHeadCache(position: Int64, length: Int, into dst: UnsafeMutablePointer<UInt8>) -> Bool {
        guard position >= 0, length > 0 else { return false }
        return state.withLock { s in
            let end = position + Int64(length)
            guard end <= Int64(s.headCache.count) else { return false }
            let startIdx = Int(position)
            let endIdx = startIdx + length
            s.headCache[startIdx..<endIdx].copyBytes(to: dst, count: length)
            return true
        }
    }

    func appendHeadCacheIfContiguous(at position: Int64, bytes: UnsafePointer<UInt8>, count: Int) {
        guard position >= 0, count > 0 else { return }
        state.withLock { s in
            let currentLen = Int64(s.headCache.count)
            guard currentLen < Int64(headCacheLimit),
                  position <= currentLen,
                  position + Int64(count) > currentLen else { return }
            let skip = Int(currentLen - position)
            let available = count - skip
            let toCopy = min(available, headCacheLimit - s.headCache.count)
            if toCopy > 0 {
                s.headCache.append(bytes.advanced(by: skip), count: toCopy)
            }
        }
    }
}

final class RemoteStreamTrackDecoder: PCMTrackDecoder, @unchecked Sendable {
    private let remoteSource: BufferedRemoteInputSource
    private var audioFileID: AudioFileID?
    private var extAudioFile: ExtAudioFileRef?
    private let clientBox: UnsafeMutableRawPointer
    public let outputFormat: AVAudioFormat
    public let sourceSampleRate: Double
    public let durationSeconds: TimeInterval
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

    init(
        remoteSource: BufferedRemoteInputSource,
        canonicalFormat: AVAudioFormat,
        fileTypeHint: AudioFileTypeID = 0
    ) throws {
        self.remoteSource = remoteSource
        self.outputFormat = canonicalFormat

        // Retain RemoteReadContext for the entire lifetime of AudioFileID/ExtAudioFileRef.
        // Released on init failure throws below, or in `deinit` after `AudioFileClose`.
        let readContext = RemoteReadContext(source: remoteSource)
        let ctxBox = Unmanaged.passRetained(readContext).toOpaque()
        self.clientBox = ctxBox

        let readProc: AudioFile_ReadProc = { clientData, position, requestCount, buffer, actualCount in
            let context = Unmanaged<RemoteReadContext>.fromOpaque(clientData).takeUnretainedValue()
            let source = context.source
            let total = source.totalLength
            guard position >= 0, requestCount > 0 else {
                actualCount.pointee = 0
                return kAudioFileEndOfFileError
            }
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

            if context.nextLogIndexIfAllowed(limit: 16) != nil {
                AppLogger.shared.step("AudioEngine", "readProc pos=\(position) req=\(clampedRequest) total=\(total)")
            }

            let dst = buffer.assumingMemoryBound(to: UInt8.self)

            // Serve header probes from the in-memory head cache once loaded.
            if context.readFromHeadCache(position: position, length: clampedRequest, into: dst) {
                actualCount.pointee = UInt32(clampedRequest)
                return noErr
            }

            // Loop until ALL requested bytes are delivered (or true EOF).
            // Returning fewer bytes than requested causes AudioFileOpenWithCallbacks to fail with 'dta?'.
            var totalCopied = 0

            while totalCopied < clampedRequest {
                let curPos = position + Int64(totalCopied)
                let need = clampedRequest - totalCopied

                if curPos != source.currentOffset {
                    let sig = BoundedSignal()
                    Task.detached(priority: .userInitiated) {
                        try? await source.seek(toOffset: curPos)
                        sig.signal()
                    }
                    if !sig.wait(timeoutSeconds: 20.0) {
                        AppLogger.shared.warning("AudioEngine", "Remote seek timed out at offset \(curPos)")
                        break
                    }
                }

                let immediate = source.read(into: dst.advanced(by: totalCopied), count: need)
                if immediate > 0 {
                    context.appendHeadCacheIfContiguous(
                        at: curPos,
                        bytes: UnsafePointer(dst.advanced(by: totalCopied)),
                        count: immediate
                    )
                    totalCopied += immediate
                    continue
                }
                if source.isAtEOF {
                    break
                }

                let sig = BoundedSignal()
                let dataBox = OSAllocatedUnfairLock(initialState: Data())
                let errBox = OSAllocatedUnfairLock<Error?>(initialState: nil)
                Task.detached(priority: .userInitiated) {
                    do {
                        let fetched = try await source.readAsync(count: need)
                        dataBox.withLock { $0 = fetched }
                    } catch {
                        errBox.withLock { $0 = error }
                    }
                    sig.signal()
                }
                if !sig.wait(timeoutSeconds: 20.0) {
                    AppLogger.shared.warning("AudioEngine", "Remote readAsync timed out at offset \(curPos) len=\(need)")
                    break
                }
                if let err = errBox.withLock({ $0 }) {
                    AppLogger.shared.error("AudioEngine", "Remote readAsync error at offset \(curPos): \(err.localizedDescription)")
                    actualCount.pointee = UInt32(totalCopied)
                    return kAudioFileUnspecifiedError
                }
                let data = dataBox.withLock { $0 }
                if data.isEmpty {
                    break
                }
                let copyCount = min(data.count, need)
                data.copyBytes(to: dst.advanced(by: totalCopied), count: copyCount)
                context.appendHeadCacheIfContiguous(
                    at: curPos,
                    bytes: UnsafePointer(dst.advanced(by: totalCopied)),
                    count: copyCount
                )
                totalCopied += copyCount
            }

            actualCount.pointee = UInt32(totalCopied)
            if totalCopied > 0 {
                return noErr
            }
            return source.isAtEOF ? kAudioFileEndOfFileError : kAudioFileUnspecifiedError
        }

        let getSizeProc: AudioFile_GetSizeProc = { clientData in
            let context = Unmanaged<RemoteReadContext>.fromOpaque(clientData).takeUnretainedValue()
            return max(0, context.source.totalLength)
        }

        var afID: AudioFileID?
        var openStatus = AudioFileOpenWithCallbacks(
            ctxBox,
            readProc,
            nil,
            getSizeProc,
            nil,
            fileTypeHint,
            &afID
        )

        // Retry without hint if hinted open failed (e.g. mislabeled container extension).
        if openStatus != noErr && fileTypeHint != 0 {
            AppLogger.shared.warning("AudioEngine", "AudioFileOpenWithCallbacks(hint=\(fileTypeHint)) failed: \(formatOSStatus(openStatus)); retrying with hint=0")
            let sig = BoundedSignal()
            Task.detached(priority: .userInitiated) {
                try? await remoteSource.seek(toOffset: 0)
                sig.signal()
            }
            _ = sig.wait(timeoutSeconds: 10.0)
            openStatus = AudioFileOpenWithCallbacks(
                ctxBox,
                readProc,
                nil,
                getSizeProc,
                nil,
                0,
                &afID
            )
        }

        guard openStatus == noErr, let afID else {
            Unmanaged<RemoteReadContext>.fromOpaque(ctxBox).release()
            let errDetail = remoteSource.lastError?.localizedDescription ?? "AudioFileOpenWithCallbacks status \(formatOSStatus(openStatus))"
            AppLogger.shared.error("AudioEngine", "Failed to open remote stream decoder for \(remoteSource.track.audioFormat): \(errDetail)")
            if let lastError = remoteSource.lastError {
                throw lastError
            }
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(openStatus),
                userInfo: [NSLocalizedDescriptionKey: "無法開啟音訊串流：\(formatOSStatus(openStatus))"]
            )
        }
        self.audioFileID = afID

        var extRef: ExtAudioFileRef?
        let wrapStatus = ExtAudioFileWrapAudioFileID(afID, false, &extRef)
        guard wrapStatus == noErr, let extRef else {
            AudioFileClose(afID)
            Unmanaged<RemoteReadContext>.fromOpaque(ctxBox).release()
            AppLogger.shared.error("AudioEngine", "ExtAudioFileWrapAudioFileID failed: \(formatOSStatus(wrapStatus))")
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(wrapStatus),
                userInfo: [NSLocalizedDescriptionKey: "無法初始化解碼器：\(formatOSStatus(wrapStatus))"]
            )
        }
        self.extAudioFile = extRef

        var fileFormat = AudioStreamBasicDescription()
        var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let getFmtStatus = ExtAudioFileGetProperty(extRef, kExtAudioFileProperty_FileDataFormat, &propSize, &fileFormat)
        if getFmtStatus != noErr {
            AppLogger.shared.warning("AudioEngine", "ExtAudioFileGetProperty(FileDataFormat) status \(formatOSStatus(getFmtStatus))")
        }

        let resolvedSourceRate = fileFormat.mSampleRate > 0 ? fileFormat.mSampleRate : canonicalFormat.sampleRate
        self.sourceSampleRate = resolvedSourceRate

        // Convert directly to canonical AVAudioEngine format (e.g. 48kHz / 2ch Float32 non-interleaved)
        // so AVAudioEngine never needs graph teardown or crashes on hi-res/mono tracks.
        var clientASBD = canonicalFormat.streamDescription.pointee
        let setFmtStatus = ExtAudioFileSetProperty(
            extRef,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        if setFmtStatus != noErr {
            ExtAudioFileDispose(extRef)
            AudioFileClose(afID)
            Unmanaged<RemoteReadContext>.fromOpaque(ctxBox).release()
            AppLogger.shared.error("AudioEngine", "ExtAudioFileSetProperty(ClientDataFormat) failed: \(formatOSStatus(setFmtStatus))")
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(setFmtStatus),
                userInfo: [NSLocalizedDescriptionKey: "不支援此音訊格式轉換：\(formatOSStatus(setFmtStatus))"]
            )
        }

        // Explicitly reset read position to frame 0 after configuring ClientDataFormat
        // so ExtAudioFileRead starts cleanly from the beginning of the stream.
        let seekZeroStatus = ExtAudioFileSeek(extRef, 0)
        if seekZeroStatus != noErr {
            AppLogger.shared.warning("AudioEngine", "ExtAudioFileSeek(0) after ClientDataFormat returned \(formatOSStatus(seekZeroStatus))")
        }

        var totalFrames: Int64 = 0
        var frameSize = UInt32(MemoryLayout<Int64>.size)
        let getLenStatus = ExtAudioFileGetProperty(extRef, kExtAudioFileProperty_FileLengthFrames, &frameSize, &totalFrames)
        if getLenStatus == noErr && totalFrames > 0 && resolvedSourceRate > 0 {
            self.durationSeconds = Double(totalFrames) / resolvedSourceRate
        } else {
            self.durationSeconds = 0
        }

        AppLogger.shared.info(
            "AudioEngine",
            "Opened remote stream decoder: format=\(remoteSource.track.audioFormat) srcSR=\(Int(resolvedSourceRate)) srcCh=\(fileFormat.mChannelsPerFrame) outSR=\(Int(canonicalFormat.sampleRate)) outCh=\(canonicalFormat.channelCount) dur=\(String(format: "%.1f", self.durationSeconds))s"
        )
    }

    deinit {
        if let extAudioFile { ExtAudioFileDispose(extAudioFile) }
        if let audioFileID { AudioFileClose(audioFileID) }
        Unmanaged<RemoteReadContext>.fromOpaque(clientBox).release()
    }

    func seek(toSeconds seconds: TimeInterval) throws {
        guard let extAudioFile else { return }
        let targetFrame = AVAudioFramePosition(max(0, seconds) * sourceSampleRate)
        let status = ExtAudioFileSeek(extAudioFile, targetFrame)
        if status != noErr {
            AppLogger.shared.error("AudioEngine", "ExtAudioFileSeek(\(targetFrame)) failed: \(formatOSStatus(status))")
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    func decode(into buffer: AVAudioPCMBuffer) throws {
        guard let extAudioFile else {
            buffer.frameLength = 0
            return
        }
        // CRITICAL: A freshly allocated AVAudioPCMBuffer has frameLength == 0, which causes
        // mutableAudioBufferList.mDataByteSize to be 0 and ExtAudioFileRead to return 0 frames immediately.
        buffer.frameLength = buffer.frameCapacity
        var framesToRead = buffer.frameCapacity
        let status = ExtAudioFileRead(extAudioFile, &framesToRead, buffer.mutableAudioBufferList)
        if status != noErr {
            buffer.frameLength = 0
            AppLogger.shared.error("AudioEngine", "ExtAudioFileRead failed: \(formatOSStatus(status))")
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
    private let canonicalFormat: AVAudioFormat
    private let engineRunningBox = OSAllocatedUnfairLock(initialState: false)

    private let offlineCacheManager: OfflineCacheManager?
    private let providerResolver: @Sendable (UUID) async -> (any RemoteMediaProvider)?

    private var activeInputSource: BufferedRemoteInputSource?
    private var activeDecoder: (any PCMTrackDecoder)?
    private var activeArtworkImage: UIImage?
    private var loadGeneration: UInt64 = 0
    private var decodeCancelToken: DecodeCancelToken?
    private let openQueue = DispatchQueue(label: "com.olien.player.audio.open", qos: .userInitiated)
    private let decodeQueue = DispatchQueue(label: "com.olien.player.audio.decode", qos: .userInitiated)
    private var progressTimer: Task<Void, Never>?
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

        // Canonical 48 kHz stereo Float32 format keeps the AVAudioEngine graph immutable across all tracks.
        let safeFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
            ?? AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        self.canonicalFormat = safeFormat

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
            let running = audioEngine.isRunning
            engineRunningBox.withLock { $0 = running }
            playerNode.play()
            playbackState = .playing
            syncNowPlaying(rate: Double(playbackRate))
        } catch {
            AppLogger.shared.error("AudioEngine", "resume failed: \(error.localizedDescription)")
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
            if decoder.supportsSeeking {
                try decoder.seek(toSeconds: clampedTime)
            }
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            let running = audioEngine.isRunning
            engineRunningBox.withLock { $0 = running }
            startDecodeLoop(decoder: decoder, itemID: item.id)
            if playbackState == .playing {
                playerNode.play()
            }
            syncNowPlaying(rate: playbackState == .playing ? Double(playbackRate) : 0.0)
        } catch {
            AppLogger.shared.error("AudioEngine", "seek(\(clampedTime)) failed: \(error.localizedDescription)")
            playbackState = .error(error.localizedDescription)
        }
    }

    public func stop() {
        loadGeneration &+= 1
        decodeCancelToken?.cancel()
        progressTimer?.cancel()
        progressTimer = nil
        engineRunningBox.withLock { $0 = false }
        playerNode.stop()
        if audioEngine.isRunning {
            audioEngine.stop()
        }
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

        // Single immutable canonical format eliminates ALL mid-playback disconnect/reconnect crashes.
        audioEngine.connect(playerNode, to: timePitchNode, format: canonicalFormat)
        audioEngine.connect(timePitchNode, to: equalizer.audioUnit, format: canonicalFormat)
        audioEngine.connect(equalizer.audioUnit, to: replayGainMixer, format: canonicalFormat)
        audioEngine.connect(replayGainMixer, to: audioEngine.mainMixerNode, format: nil)
        audioEngine.prepare()
        isEngineConfigured = true
        AppLogger.shared.info("AudioEngine", "Configured immutable audio graph at \(Int(canonicalFormat.sampleRate))Hz / \(canonicalFormat.channelCount)ch")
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

        AppLogger.shared.step(
            "AudioEngine",
            "Loading track: format=\(item.track.audioFormat) size=\(item.track.fileSize) ext=\((item.track.filePath as NSString).pathExtension)"
        )

        do {
            AppLogger.shared.step("AudioEngine", "Step 1: activating AVAudioSession")
            try sessionCoordinator.activate()

            let inputSource: BufferedRemoteInputSource
            if let prebuffered = gaplessScheduler.consumePreparedSource(for: item.id) {
                inputSource = prebuffered
                AppLogger.shared.step("AudioEngine", "Step 2: using prebuffered source")
            } else {
                guard let provider = await providerResolver(item.track.serverID) else {
                    if loadGeneration == myGeneration {
                        let msg = "無法連線到媒體伺服器，請檢查設定。"
                        AppLogger.shared.error("AudioEngine", "Provider resolver returned nil for serverID=\(item.track.serverID.uuidString)")
                        playbackState = .error(msg)
                    }
                    return
                }
                let source = BufferedRemoteInputSource(
                    track: item.track,
                    provider: provider,
                    offlineCacheManager: offlineCacheManager
                )
                AppLogger.shared.step("AudioEngine", "Step 3: opening BufferedRemoteInputSource")
                try await source.open()
                inputSource = source
                AppLogger.shared.step("AudioEngine", "Step 3 OK: totalLength=\(source.totalLength)")
            }

            guard loadGeneration == myGeneration else {
                inputSource.close()
                return
            }
            activeInputSource = inputSource

            AppLogger.shared.step("AudioEngine", "Step 4: creating decoder")
            let decoder = try await makeDecoder(for: item.track, inputSource: inputSource)
            AppLogger.shared.step("AudioEngine", "Step 4 OK: decoder ready dur=\(String(format: "%.1f", decoder.durationSeconds))s")
            guard loadGeneration == myGeneration else {
                return
            }
            activeDecoder = decoder
            if decoder.durationSeconds > 0 {
                duration = decoder.durationSeconds
            }

            AppLogger.shared.step("AudioEngine", "Step 5: starting AVAudioEngine (isRunning=\(audioEngine.isRunning))")
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            let running = audioEngine.isRunning
            engineRunningBox.withLock { $0 = running }

            AppLogger.shared.step("AudioEngine", "Step 6: starting decode loop & playerNode.play")
            startDecodeLoop(decoder: decoder, itemID: item.id)
            if !isCastActive {
                playerNode.play()
                playbackState = .playing
                AppLogger.shared.step("AudioEngine", "Step 7: syncing NowPlaying")
                syncNowPlaying(rate: Double(playbackRate))
            } else {
                playbackState = .casted
            }
            startProgressMonitor()
            AppLogger.shared.step("AudioEngine", "Step 8: playback started successfully")
        } catch {
            if loadGeneration == myGeneration {
                let message = activeInputSource?.lastError?.localizedDescription ?? error.localizedDescription
                AppLogger.shared.error("AudioEngine", "loadAndPlay failed: \(message)")
                playbackState = .error(message)
            }
        }
    }

    private func makeDecoder(for track: Track, inputSource: BufferedRemoteInputSource) async throws -> any PCMTrackDecoder {
        let canonical = self.canonicalFormat
        if let localURL = await offlineCacheManager?.cachedFileURL(for: track) {
            AppLogger.shared.step("AudioEngine", "Decoding from offline cache: \(localURL.lastPathComponent)")
            return try await withCheckedThrowingContinuation { continuation in
                openQueue.async {
                    do {
                        let decoder = try SFBLocalTrackDecoder(url: localURL, canonicalFormat: canonical)
                        continuation.resume(returning: decoder)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        let hint = RemoteStreamTrackDecoder.fileTypeHint(
            filePath: track.filePath,
            audioFormat: track.audioFormat
        )
        AppLogger.shared.step("AudioEngine", "Opening RemoteStreamTrackDecoder on GCD queue (hint=\(hint))")
        return try await withCheckedThrowingContinuation { continuation in
            openQueue.async {
                do {
                    let decoder = try RemoteStreamTrackDecoder(
                        remoteSource: inputSource,
                        canonicalFormat: canonical,
                        fileTypeHint: hint
                    )
                    continuation.resume(returning: decoder)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func startDecodeLoop(decoder: any PCMTrackDecoder, itemID: UUID) {
        decodeCancelToken?.cancel()
        let token = DecodeCancelToken()
        decodeCancelToken = token

        let format = decoder.outputFormat
        let frameCapacity: AVAudioFrameCount = 8192
        let playerNode = self.playerNode
        let engineRunningBox = self.engineRunningBox

        decodeQueue.async { [weak self] in
            let gate = InFlightBufferGate(limit: 4)
            var didEmitError: String?
            var totalFramesDecoded: Int64 = 0
            var loggedFirstBuffer = false

            while !token.isCancelled {
                guard gate.waitForSlot(isCancelled: { token.isCancelled }) else {
                    break
                }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
                    gate.releaseSlot()
                    didEmitError = "無法建立音訊緩衝區。"
                    break
                }
                do {
                    try decoder.decode(into: buffer)
                } catch {
                    gate.releaseSlot()
                    didEmitError = error.localizedDescription
                    AppLogger.shared.error("AudioEngine", "Decode loop error: \(error.localizedDescription)")
                    break
                }
                if buffer.frameLength == 0 {
                    gate.releaseSlot()
                    break
                }
                totalFramesDecoded += Int64(buffer.frameLength)
                if !loggedFirstBuffer {
                    loggedFirstBuffer = true
                    AppLogger.shared.step(
                        "AudioEngine",
                        "First decoded buffer: frames=\(buffer.frameLength) sr=\(Int(format.sampleRate)) ch=\(format.channelCount)"
                    )
                }
                // Never call scheduleBuffer on a stopped engine — prevents ObjC NSException crashes.
                guard !token.isCancelled, engineRunningBox.withLock({ $0 }) else {
                    gate.releaseSlot()
                    break
                }

                playerNode.scheduleBuffer(buffer) {
                    gate.releaseSlot()
                }
            }

            if !token.isCancelled {
                gate.waitUntilDrained(timeoutSeconds: 3.0)
                if let errMessage = didEmitError {
                    Task { @MainActor [weak self] in
                        guard let self, self.queue.currentItem?.id == itemID else { return }
                        self.playbackState = .error(errMessage)
                    }
                } else if totalFramesDecoded == 0 {
                    AppLogger.shared.error("AudioEngine", "Decoder returned 0 frames without error — halting instead of auto-skipping queue.")
                    Task { @MainActor [weak self] in
                        guard let self, self.queue.currentItem?.id == itemID else { return }
                        self.playbackState = .error("解碼器未輸出音訊資料 (0 frames)")
                    }
                } else {
                    Task { @MainActor [weak self] in
                        await self?.handleTrackDecodeCompleted(for: itemID)
                    }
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
                   self.audioEngine.isRunning,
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

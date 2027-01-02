@preconcurrency import AudioToolbox
@preconcurrency import AVFoundation
import Core
import CryptoKit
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

/// Slices any underlying `PCMTrackDecoder` to a virtual CUE sheet track's `[startSeconds, endSeconds]` range,
/// exposing relative `[0, duration]` timestamps and exact EOF for seamless gapless transitions between sub-tracks.
final class CueRangeTrackDecoder: PCMTrackDecoder, @unchecked Sendable {
    private let underlying: any PCMTrackDecoder
    private let startSeconds: TimeInterval
    private let maxFrames: AVAudioFramePosition?
    private var framesEmitted: AVAudioFramePosition = 0
    public let outputFormat: AVAudioFormat
    public let sourceSampleRate: Double
    public let durationSeconds: TimeInterval

    init(
        underlying: any PCMTrackDecoder,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval?
    ) throws {
        self.underlying = underlying
        self.outputFormat = underlying.outputFormat
        self.sourceSampleRate = underlying.sourceSampleRate
        let clampedStart = max(0, startSeconds)
        self.startSeconds = clampedStart

        if clampedStart > 0 && underlying.supportsSeeking {
            try underlying.seek(toSeconds: clampedStart)
        }

        let resolvedEnd: TimeInterval?
        if let endSeconds, endSeconds > clampedStart {
            resolvedEnd = endSeconds
        } else if underlying.durationSeconds > clampedStart {
            resolvedEnd = underlying.durationSeconds
        } else {
            resolvedEnd = nil
        }

        if let resolvedEnd {
            let span = max(0, resolvedEnd - clampedStart)
            self.durationSeconds = span
            if let endSeconds, endSeconds > clampedStart {
                self.maxFrames = AVAudioFramePosition(ceil(span * outputFormat.sampleRate))
            } else {
                self.maxFrames = nil
            }
        } else {
            self.durationSeconds = 0
            self.maxFrames = nil
        }
    }

    var supportsSeeking: Bool { underlying.supportsSeeking }

    func seek(toSeconds seconds: TimeInterval) throws {
        let clampedRelative = durationSeconds > 0
            ? max(0, min(seconds, durationSeconds))
            : max(0, seconds)
        try underlying.seek(toSeconds: startSeconds + clampedRelative)
        framesEmitted = AVAudioFramePosition(clampedRelative * outputFormat.sampleRate)
    }

    func decode(into buffer: AVAudioPCMBuffer) throws {
        if let maxFrames {
            let remaining = maxFrames - framesEmitted
            if remaining <= 0 {
                buffer.frameLength = 0
                return
            }
            try underlying.decode(into: buffer)
            if buffer.frameLength == 0 {
                return
            }
            if AVAudioFramePosition(buffer.frameLength) > remaining {
                buffer.frameLength = AVAudioFrameCount(remaining)
            }
            framesEmitted += AVAudioFramePosition(buffer.frameLength)
        } else {
            try underlying.decode(into: buffer)
            framesEmitted += AVAudioFramePosition(buffer.frameLength)
        }
    }
}

/// Bounded local file cache used to stream Monkey's Audio (`.ape`) files so `SFBAudioEngine`
/// (`AudioDecoder(url:)`) can decode and seek `.ape` + CUE albums natively on iOS.
actor APELocalFileCache {
    static let shared = APELocalFileCache()

    private let cacheDirectory: URL
    private let maxTotalBytes: Int64 = 1_500 * 1024 * 1024
    private let fileManager = FileManager.default

    init() {
        let fm = FileManager.default
        let root = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        self.cacheDirectory = root.appendingPathComponent("APECache", isDirectory: true)
        try? fm.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
    }

    func cachedOrDownload(
        track: Track,
        provider: any RemoteMediaProvider,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let key = "\(track.serverID.uuidString)|\(track.filePath)"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let finalURL = cacheDirectory.appendingPathComponent("\(hash).ape", isDirectory: false)

        if fileManager.fileExists(atPath: finalURL.path) {
            let attrs = try? fileManager.attributesOfItem(atPath: finalURL.path)
            let existingSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            if existingSize > 0 && (track.fileSize <= 0 || existingSize == track.fileSize) {
                try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: finalURL.path)
                await onProgress?(1.0)
                return finalURL
            }
        }

        let partURL = cacheDirectory.appendingPathComponent("\(hash).ape.part", isDirectory: false)
        try? fileManager.removeItem(at: partURL)
        fileManager.createFile(atPath: partURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: partURL)
        defer { try? handle.close() }

        let totalExpected = track.fileSize > 0 ? track.fileSize : ((try? await provider.stat(path: track.filePath).size) ?? 0)
        var written: Int64 = 0
        var lastReported: Double = 0

        let stream = try await provider.openReadStream(path: track.filePath, offset: 0)
        do {
            for try await chunk in stream {
                try Task.checkCancellation()
                guard !chunk.isEmpty else { continue }
                try handle.write(contentsOf: chunk)
                written += Int64(chunk.count)
                if totalExpected > 0 {
                    let progress = min(1.0, Double(written) / Double(totalExpected))
                    if progress - lastReported >= 0.05 || progress >= 1.0 {
                        lastReported = progress
                        await onProgress?(progress)
                    }
                }
            }
            try handle.synchronize()
        } catch {
            try? fileManager.removeItem(at: partURL)
            throw error
        }

        try? fileManager.removeItem(at: finalURL)
        try fileManager.moveItem(at: partURL, to: finalURL)
        pruneIfNeeded(keeping: finalURL)
        await onProgress?(1.0)
        return finalURL
    }

    private func pruneIfNeeded(keeping newestURL: URL) {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var items: [(url: URL, size: Int64, date: Date)] = []
        var totalSize: Int64 = 0
        for url in urls where url.pathExtension.lowercased() == "ape" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentModificationDate ?? .distantPast
            items.append((url, size, date))
            totalSize += size
        }
        guard totalSize > maxTotalBytes else { return }
        for item in items.sorted(by: { $0.date < $1.date }) {
            guard totalSize > maxTotalBytes else { break }
            if item.url == newestURL { continue }
            try? fileManager.removeItem(at: item.url)
            totalSize -= item.size
        }
    }
}

/// Thread-safe context retained for the full lifetime of an `AudioFileID` / `ExtAudioFileRef`
/// callback session so `clientData` is never freed before `AudioFileClose`.
/// - During header probing: caches up to 32 disjoint 64 KB segments (2 MB max) so MP4/M4A
///   `moov` and ID3v1/ID3v2 jumps complete in ~2 HTTP requests instead of 10+.
/// - Always (even after probing finishes): keeps a 512 KB rolling history window and serves
///   contiguous partial cached prefixes so overlapping MP3 sliding-window reads and backward
///   4-byte frame header re-reads hit RAM instantaneously without wiping `RingBuffer` or firing
///   duplicate HTTP requests!
final class RemoteReadContext: @unchecked Sendable {
    struct CachedSegment {
        let offset: Int64
        let data: Data
        var endOffset: Int64 { offset + Int64(data.count) }
    }

    let source: BufferedRemoteInputSource
    let probeBlockSize = 64 * 1024
    let maxCachedBytes = 2 * 1024 * 1024
    let maxSegments = 32
    let recentWindowLimit = 512 * 1024
    private let lock = NSLock()
    private var segments: [CachedSegment] = []
    private var totalCachedBytes = 0
    private var recentOffset: Int64 = 0
    private var recentData = Data()
    private var logCount = 0
    private var isProbingHeader = true

    init(source: BufferedRemoteInputSource) {
        self.source = source
    }

    func finishHeaderProbe() {
        lock.lock()
        isProbingHeader = false
        lock.unlock()
    }

    func isHeaderProbeActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isProbingHeader
    }

    func nextLogIndexIfAllowed(limit: Int = 16) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard logCount < limit else { return nil }
        logCount += 1
        return logCount
    }

    /// Copies the longest contiguous cached prefix starting at `position` (stitching across
    /// the rolling history window and header probe segments) up to `maxLength` bytes.
    /// Returns the number of contiguous bytes copied into `dst`.
    func readCachedPrefix(position: Int64, maxLength: Int, into dst: UnsafeMutablePointer<UInt8>) -> Int {
        guard position >= 0, maxLength > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        var copied = 0
        while copied < maxLength {
            let curPos = position + Int64(copied)
            let remaining = maxLength - copied
            var step = 0

            // 1. Check rolling history window first (covers MP3 sliding-window & backward header re-reads).
            let recentEnd = recentOffset + Int64(recentData.count)
            if !recentData.isEmpty && curPos >= recentOffset && curPos < recentEnd {
                let avail = Int(min(Int64(remaining), recentEnd - curPos))
                let relStart = Int(curPos - recentOffset)
                let startIdx = recentData.startIndex + relStart
                recentData[startIdx..<(startIdx + avail)].copyBytes(to: dst.advanced(by: copied), count: avail)
                step = avail
            } else {
                // 2. Check disjoint header probe segments (most recent first).
                for seg in segments.reversed() where curPos >= seg.offset && curPos < seg.endOffset {
                    let avail = Int(min(Int64(remaining), seg.endOffset - curPos))
                    let relStart = Int(curPos - seg.offset)
                    let startIdx = seg.data.startIndex + relStart
                    seg.data[startIdx..<(startIdx + avail)].copyBytes(to: dst.advanced(by: copied), count: avail)
                    step = avail
                    break
                }
            }

            if step == 0 {
                break
            }
            copied += step
        }
        return copied
    }

    func readFromCache(position: Int64, length: Int, into dst: UnsafeMutablePointer<UInt8>) -> Bool {
        readCachedPrefix(position: position, maxLength: length, into: dst) == length
    }

    func recordRecentRead(at offset: Int64, bytes: UnsafePointer<UInt8>, count: Int) {
        guard offset >= 0, count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        let incomingEnd = offset + Int64(count)
        let recentEnd = recentOffset + Int64(recentData.count)
        if recentData.isEmpty {
            if count > recentWindowLimit {
                let skip = count - recentWindowLimit
                recentOffset = offset + Int64(skip)
                recentData = Data(bytes: bytes.advanced(by: skip), count: recentWindowLimit)
            } else {
                recentOffset = offset
                recentData = Data(bytes: bytes, count: count)
            }
        } else if offset >= recentOffset && offset <= recentEnd {
            // Overlapping or contiguous forward read — append only the new tail bytes.
            if incomingEnd > recentEnd {
                let skip = Int(recentEnd - offset)
                let addCount = count - skip
                if addCount > 0 {
                    recentData.append(bytes.advanced(by: skip), count: addCount)
                }
            }
        } else if offset < recentOffset && incomingEnd >= recentOffset {
            // Overlapping backward read — prepend incoming bytes while keeping newer cached tail.
            var merged = Data(bytes: bytes, count: count)
            if recentEnd > incomingEnd {
                let keepRelStart = Int(incomingEnd - recentOffset)
                let keepStartIdx = recentData.startIndex + keepRelStart
                merged.append(recentData[keepStartIdx..<recentData.endIndex])
            }
            recentOffset = offset
            recentData = merged
        } else {
            // Disjoint jump — reset rolling window to this new region.
            if count > recentWindowLimit {
                let skip = count - recentWindowLimit
                recentOffset = offset + Int64(skip)
                recentData = Data(bytes: bytes.advanced(by: skip), count: recentWindowLimit)
            } else {
                recentOffset = offset
                recentData = Data(bytes: bytes, count: count)
            }
        }
        if recentData.count > recentWindowLimit {
            let trim = recentData.count - recentWindowLimit
            recentData = Data(recentData.dropFirst(trim))
            recentOffset += Int64(trim)
        }
    }

    func storeSegment(at offset: Int64, bytes: UnsafePointer<UInt8>, count: Int) {
        guard offset >= 0, count > 0, count <= maxCachedBytes else { return }
        let segData = Data(bytes: bytes, count: count)
        lock.lock()
        defer { lock.unlock() }
        let newEnd = offset + Int64(count)
        // Skip if fully covered by an existing segment.
        if segments.contains(where: { offset >= $0.offset && newEnd <= $0.endOffset }) {
            return
        }
        segments.append(CachedSegment(offset: offset, data: segData))
        totalCachedBytes += count
        while (totalCachedBytes > maxCachedBytes || segments.count > maxSegments), !segments.isEmpty {
            let removed = segments.removeFirst()
            totalCachedBytes -= removed.data.count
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

        let openStartedAt = Date()
        let readProc: AudioFile_ReadProc = { clientData, position, requestCount, buffer, actualCount in
            let context = Unmanaged<RemoteReadContext>.fromOpaque(clientData).takeUnretainedValue()
            let source = context.source
            if source.isClosed {
                actualCount.pointee = 0
                return kAudioFileEndOfFileError
            }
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

            // During header probing, fetch a full 64 KB block into the segment cache on cache miss
            // so adjacent 8-byte MP4 box probes hit RAM instead of making 10+ HTTP round-trips.
            let shouldPrefetchBlock = context.isHeaderProbeActive() && clampedRequest < context.probeBlockSize
            let targetReadLength: Int
            if shouldPrefetchBlock {
                if total > 0 {
                    targetReadLength = Int(min(Int64(context.probeBlockSize), total - position))
                } else {
                    targetReadLength = context.probeBlockSize
                }
            } else {
                targetReadLength = clampedRequest
            }

            let scratch: UnsafeMutablePointer<UInt8>
            let allocatedScratch: UnsafeMutablePointer<UInt8>?
            if targetReadLength > clampedRequest {
                let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: targetReadLength)
                scratch = buf
                allocatedScratch = buf
            } else {
                scratch = dst
                allocatedScratch = nil
            }
            defer { allocatedScratch?.deallocate() }

            // Serve any contiguous cached prefix directly from RAM (including full hits AND
            // overlapping MP3 sliding-window reads where only the trailing bytes need to come
            // sequentially from `source` without triggering a backward seek / HTTP restart!).
            let prefixHit = context.readCachedPrefix(position: position, maxLength: targetReadLength, into: scratch)
            if prefixHit >= clampedRequest {
                if allocatedScratch != nil {
                    dst.update(from: scratch, count: clampedRequest)
                }
                actualCount.pointee = UInt32(clampedRequest)
                return noErr
            }

            // Loop until ALL requested bytes are delivered (or true EOF).
            // Returning fewer bytes than requested causes AudioFileOpenWithCallbacks to fail with 'dta?'.
            var totalCopied = prefixHit

            while totalCopied < targetReadLength {
                let curPos = position + Int64(totalCopied)
                let need = targetReadLength - totalCopied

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

                let immediate = source.read(into: scratch.advanced(by: totalCopied), count: need)
                if immediate > 0 {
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
                    let delivered = min(totalCopied, clampedRequest)
                    if allocatedScratch != nil && delivered > 0 {
                        dst.update(from: scratch, count: delivered)
                    }
                    actualCount.pointee = UInt32(delivered)
                    return kAudioFileUnspecifiedError
                }
                let data = dataBox.withLock { $0 }
                if data.isEmpty {
                    break
                }
                let copyCount = min(data.count, need)
                data.copyBytes(to: scratch.advanced(by: totalCopied), count: copyCount)
                totalCopied += copyCount
            }

            if totalCopied > prefixHit {
                // Always record into the rolling 512 KB backward-seek window (prevents MP3 frame re-read storms).
                context.recordRecentRead(at: position, bytes: UnsafePointer(scratch), count: totalCopied)
                if context.isHeaderProbeActive() {
                    context.storeSegment(at: position, bytes: UnsafePointer(scratch), count: totalCopied)
                }
            }

            let delivered = min(totalCopied, clampedRequest)
            if allocatedScratch != nil && delivered > 0 {
                dst.update(from: scratch, count: delivered)
            }
            actualCount.pointee = UInt32(delivered)
            if delivered > 0 {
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
        // Header probing is complete; switch to linear streaming mode (no extra 64 KB prefetch allocations).
        readContext.finishHeaderProbe()

        // Avoid kExtAudioFileProperty_FileLengthFrames on remote MP3/AAC streams because without a
        // Xing/VBRI header CoreAudio scans the ENTIRE file over HTTP/WebDAV before returning!
        let isStreamScannedFormat = (fileTypeHint == kAudioFileMP3Type || fileTypeHint == kAudioFileAAC_ADTSType)
            || fileFormat.mFormatID == kAudioFormatMPEGLayer3
            || fileFormat.mFormatID == kAudioFormatMPEG4AAC
        var resolvedDuration: TimeInterval = 0
        if !isStreamScannedFormat {
            var totalFrames: Int64 = 0
            var frameSize = UInt32(MemoryLayout<Int64>.size)
            let getLenStatus = ExtAudioFileGetProperty(extRef, kExtAudioFileProperty_FileLengthFrames, &frameSize, &totalFrames)
            if getLenStatus == noErr && totalFrames > 0 && resolvedSourceRate > 0 {
                resolvedDuration = Double(totalFrames) / resolvedSourceRate
            }
        }
        if resolvedDuration <= 0 {
            var estDuration: Float64 = 0
            var estSize = UInt32(MemoryLayout<Float64>.size)
            let estStatus = AudioFileGetProperty(afID, kAudioFilePropertyEstimatedDuration, &estSize, &estDuration)
            if estStatus == noErr && estDuration.isFinite && estDuration > 0 {
                resolvedDuration = estDuration
            } else if remoteSource.track.duration > 0 {
                resolvedDuration = remoteSource.track.duration
            }
        }
        self.durationSeconds = resolvedDuration

        let openMs = Int(Date().timeIntervalSince(openStartedAt) * 1000)
        AppLogger.shared.info(
            "AudioEngine",
            "Opened remote stream decoder: format=\(remoteSource.track.audioFormat) srcSR=\(Int(resolvedSourceRate)) srcCh=\(fileFormat.mChannelsPerFrame) outSR=\(Int(canonicalFormat.sampleRate)) outCh=\(canonicalFormat.channelCount) dur=\(String(format: "%.1f", self.durationSeconds))s openMs=\(openMs)"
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
    public private(set) var isCastPlaying: Bool = false

    /// Called whenever `currentTrack` changes (including auto-advance / next / previous / stop).
    public var onTrackChanged: (@MainActor (Track?) -> Void)?

    /// Optional Chromecast transport hooks wired by `CastSessionCoordinator`.
    public var onCastLoadQueue: (@MainActor (_ startPosition: TimeInterval) async -> Void)?
    public var onCastPlayPause: (@MainActor () -> Void)?
    public var onCastPause: (@MainActor () -> Void)?
    public var onCastSeek: (@MainActor (_ position: TimeInterval) -> Void)?
    public var onCastNext: (@MainActor () -> Void)?
    public var onCastPrevious: (@MainActor () -> Void)?
    public var onCastPlaybackModeChanged: (@MainActor (_ repeatMode: RepeatMode, _ isShuffled: Bool) -> Void)?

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
    private let openQueue = DispatchQueue(label: "com.olein.player.audio.open", qos: .userInitiated)
    private let decodeQueue = DispatchQueue(label: "com.olein.player.audio.decode", qos: .userInitiated)
    private var progressTimer: Task<Void, Never>?
    private var seekOffsetSeconds: TimeInterval = 0
    private var trackStartPlayerSampleTime: AVAudioFramePosition = 0
    private var isEngineConfigured = false
    private var routeDisconnectPausedAt: Date?
    private var routeResumeTask: Task<Void, Never>?
    private var needsEngineResyncAfterConfigChange = false
    private var wasPlayingBeforeInterruption = false
    private var lastPeriodicNowPlayingSyncAt: Date = .distantPast
    nonisolated(unsafe) private var engineConfigObserver: NSObjectProtocol?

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

    deinit {
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
        }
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
        if isCastActive {
            onCastPause?()
            return
        }
        pauseInternal(clearRouteResume: true)
    }

    private func pauseInternal(clearRouteResume: Bool) {
        if clearRouteResume {
            routeDisconnectPausedAt = nil
            routeResumeTask?.cancel()
            routeResumeTask = nil
            wasPlayingBeforeInterruption = false
        }
        guard playbackState == .playing || playbackState == .buffering else { return }
        playerNode.pause()
        playbackState = .paused
        syncNowPlaying(rate: 0.0)
    }

    private func pauseForRouteDisconnect() {
        routeResumeTask?.cancel()
        routeResumeTask = nil
        if playbackState == .playing || playbackState == .buffering {
            routeDisconnectPausedAt = Date()
            pauseInternal(clearRouteResume: false)
        }
    }

    public func resume() {
        guard !isCastActive else { return }
        guard currentTrack != nil else { return }
        routeDisconnectPausedAt = nil
        routeResumeTask?.cancel()
        routeResumeTask = nil
        do {
            try sessionCoordinator.activate()
            if !audioEngine.isRunning {
                audioEngine.prepare()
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
        let effectiveRate: Double
        if isCastActive || playbackState == .casted {
            effectiveRate = isCastPlaying ? 1.0 : 0.0
        } else {
            effectiveRate = playbackState == .playing ? Double(playbackRate) : 0.0
        }
        syncNowPlaying(rate: effectiveRate)
    }

    /// Updates `currentTrack?.isFavorite` in memory after a DB write so player UI stays in sync.
    public func updateCurrentTrackFavorite(_ isFavorite: Bool, trackID: UUID) {
        guard var track = currentTrack, track.id == trackID else { return }
        track.isFavorite = isFavorite
        currentTrack = track
    }

    public func togglePlayPause() {
        if isCastActive {
            onCastPlayPause?()
            return
        }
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
        if isCastActive {
            currentTrack = next.track
            elapsedTime = 0
            seekOffsetSeconds = 0
            duration = next.track.duration
            onTrackChanged?(next.track)
            if let onCastNext {
                onCastNext()
            } else {
                await onCastLoadQueue?(0)
            }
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
        if isCastActive {
            currentTrack = prev.track
            elapsedTime = 0
            seekOffsetSeconds = 0
            duration = prev.track.duration
            onTrackChanged?(prev.track)
            if let onCastPrevious {
                onCastPrevious()
            } else {
                await onCastLoadQueue?(0)
            }
            return
        }
        await loadAndPlay(item: prev)
    }

    public func seek(to time: TimeInterval) async {
        let clampedTime = max(0, min(time, duration > 0 ? duration : time))
        if isCastActive {
            seekOffsetSeconds = clampedTime
            elapsedTime = clampedTime
            onCastSeek?(clampedTime)
            return
        }
        guard let item = queue.currentItem, (activeInputSource != nil || activeDecoder != nil) else { return }
        seekOffsetSeconds = clampedTime
        trackStartPlayerSampleTime = 0
        elapsedTime = clampedTime

        decodeCancelToken?.cancel()
        gaplessScheduler.invalidatePrepared()
        playerNode.stop()

        do {
            let decoder: any PCMTrackDecoder
            if let existing = activeDecoder {
                decoder = existing
            } else if let inputSource = activeInputSource {
                try await inputSource.seek(toOffset: 0)
                decoder = try await makeDecoder(for: item.track, inputSource: inputSource)
                activeDecoder = decoder
            } else {
                return
            }
            if decoder.supportsSeeking {
                try decoder.seek(toSeconds: clampedTime)
            }
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            let running = audioEngine.isRunning
            engineRunningBox.withLock { $0 = running }
            if let inputSource = activeInputSource {
                startDecodeLoop(decoder: decoder, inputSource: inputSource, itemID: item.id)
            } else {
                startLocalOnlyDecodeLoop(decoder: decoder, itemID: item.id)
            }
            if playbackState == .playing {
                playerNode.play()
            }
            syncNowPlaying(rate: playbackState == .playing ? Double(playbackRate) : 0.0)
            evaluateGaplessIfNeeded()
        } catch {
            AppLogger.shared.error("AudioEngine", "seek(\(clampedTime)) failed: \(error.localizedDescription)")
            playbackState = .error(error.localizedDescription)
        }
    }

    public func stop() {
        loadGeneration &+= 1
        routeDisconnectPausedAt = nil
        routeResumeTask?.cancel()
        routeResumeTask = nil
        needsEngineResyncAfterConfigChange = false
        wasPlayingBeforeInterruption = false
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
        seekOffsetSeconds = 0
        trackStartPlayerSampleTime = 0
        duration = 0
        bufferProgress = 0
        isCastPlaying = false
        playbackState = .idle
        nowPlayingBridge.updateNowPlaying(track: nil, elapsedTime: 0, duration: 0, playbackRate: 0)
        onTrackChanged?(nil)
    }

    // MARK: - Chromecast Handoff Hooks

    /// Pauses and tears down local decoding when a Chromecast session connects so playback
    /// runs exclusively on Chromecast (no phantom local decoding or drift on disconnect).
    public func handleCastDidConnect() {
        loadGeneration &+= 1
        wasPlayingBeforeInterruption = false
        isCastActive = true
        isCastPlaying = true
        decodeCancelToken?.cancel()
        decodeCancelToken = nil
        progressTimer?.cancel()
        progressTimer = nil
        gaplessScheduler.invalidatePrepared()
        playerNode.stop()
        activeDecoder = nil
        activeInputSource?.close()
        activeInputSource = nil
        playbackState = .casted
        if !isCastPlaying {
            syncNowPlaying(rate: 0.0)
        }
    }

    /// Updates UI-visible track, elapsed time, duration, and play state from Chromecast status updates.
    public func applyRemoteCastState(
        track: Track?,
        elapsedTime remoteElapsed: TimeInterval,
        duration remoteDuration: TimeInterval,
        isPlaying: Bool
    ) {
        guard isCastActive else { return }
        if let track, track.id != currentTrack?.id {
            currentTrack = track
            onTrackChanged?(track)
        }
        self.elapsedTime = max(0, remoteElapsed)
        if remoteDuration > 0 {
            self.duration = remoteDuration
        }
        self.isCastPlaying = isPlaying
    }

    /// Resumes local playback cleanly for the *current* queue item at `position` when Chromecast disconnects.
    public func handleCastDidDisconnect(resumeAt position: TimeInterval?) async {
        isCastActive = false
        isCastPlaying = false
        guard let item = queue.currentItem else {
            playbackState = .idle
            return
        }
        await loadAndPlay(item: item, startAt: max(0, position ?? elapsedTime))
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
            self?.pauseForRouteDisconnect()
        }
        sessionCoordinator.onRouteSwitchedToExternalOutput = { [weak self] portName, _ in
            self?.handleExternalRouteSwitched(portName: portName)
        }
        sessionCoordinator.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            let wasPlaying = (self.playbackState == .playing || self.playbackState == .buffering)
            self.wasPlayingBeforeInterruption = wasPlaying
            AppLogger.shared.info(
                "AudioEngine",
                "Interruption began (wasPlaying=\(wasPlaying), castActive=\(self.isCastActive))"
            )
            self.pauseInternal(clearRouteResume: false)
        }
        sessionCoordinator.onInterruptionEnded = { [weak self] shouldResume in
            guard let self else { return }
            let wasPlaying = self.wasPlayingBeforeInterruption
            self.wasPlayingBeforeInterruption = false
            guard !self.isCastActive else {
                AppLogger.shared.info("AudioEngine", "Interruption ended during Cast — ignoring local resume")
                return
            }
            let allowResume = AudioRouteChangePolicy.shouldResumeAfterInterruption(
                wasPlayingBeforeInterruption: wasPlaying,
                systemShouldResume: shouldResume
            )
            if allowResume {
                AppLogger.shared.info("AudioEngine", "Interruption ended — resuming playback (wasPlaying=true, systemShouldResume=true)")
                self.resume()
            } else {
                AppLogger.shared.info(
                    "AudioEngine",
                    "Interruption ended — staying paused (wasPlaying=\(wasPlaying), systemShouldResume=\(shouldResume))"
                )
            }
        }
        queue.onPlaybackModeChanged = { [weak self] repeatMode, isShuffled in
            guard let self, self.isCastActive else { return }
            self.onCastPlaybackModeChanged?(repeatMode, isShuffled)
        }

        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAudioEngineConfigurationChange()
            }
        }

        nowPlayingBridge.onPlay = { [weak self] in
            guard let self else { return }
            if self.isCastActive {
                if !self.isCastPlaying {
                    self.onCastPlayPause?()
                }
                return
            }
            self.resume()
        }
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

    private func handleAudioEngineConfigurationChange() {
        guard !isCastActive, currentTrack != nil else { return }
        let running = audioEngine.isRunning
        engineRunningBox.withLock { $0 = running }
        needsEngineResyncAfterConfigChange = true
        let outputStatus = sessionCoordinator.currentOutputStatus()
        AppLogger.shared.info(
            "AudioEngine",
            "AVAudioEngineConfigurationChange (isRunning=\(running), state=\(String(describing: playbackState)), pos=\(String(format: "%.1f", elapsedTime))s, externalOutput=\(outputStatus.hasExternalOutput), route=[\(outputStatus.routeDescription)])"
        )
        let isActivelyPlaying = (playbackState == .playing || playbackState == .buffering)
        let shouldResumeFromDisconnect = AudioRouteChangePolicy.shouldAutoResume(
            pausedByDisconnectAt: routeDisconnectPausedAt,
            hasExternalOutput: outputStatus.hasExternalOutput
        )
        if isActivelyPlaying || shouldResumeFromDisconnect {
            scheduleExternalRouteResume(reason: "configChange")
        } else if routeDisconnectPausedAt != nil {
            if !AudioRouteChangePolicy.isWithinAutoResumeWindow(pausedByDisconnectAt: routeDisconnectPausedAt) {
                routeDisconnectPausedAt = nil
                AppLogger.shared.info(
                    "AudioEngine",
                    "Skipping auto-resume after configChange — disconnect auto-resume window expired (route=[\(outputStatus.routeDescription)])"
                )
            } else if !outputStatus.hasExternalOutput {
                AppLogger.shared.info(
                    "AudioEngine",
                    "Skipping auto-resume after configChange — output is built-in/non-external ([\(outputStatus.routeDescription)]); staying paused safely"
                )
            }
        }
    }

    private func handleExternalRouteSwitched(portName: String) {
        guard !isCastActive, currentTrack != nil else { return }
        let outputStatus = sessionCoordinator.currentOutputStatus()
        let isActivelyPlaying = (playbackState == .playing || playbackState == .buffering)
        let shouldResumeFromDisconnect = AudioRouteChangePolicy.shouldAutoResume(
            pausedByDisconnectAt: routeDisconnectPausedAt,
            hasExternalOutput: outputStatus.hasExternalOutput
        )
        guard isActivelyPlaying || shouldResumeFromDisconnect else {
            if routeDisconnectPausedAt != nil,
               !AudioRouteChangePolicy.isWithinAutoResumeWindow(pausedByDisconnectAt: routeDisconnectPausedAt) {
                routeDisconnectPausedAt = nil
            }
            AppLogger.shared.info(
                "AudioEngine",
                "Route switched to '\(portName)' while paused — staying paused (externalOutput=\(outputStatus.hasExternalOutput), route=[\(outputStatus.routeDescription)])."
            )
            return
        }
        scheduleExternalRouteResume(reason: "routeSwitch:\(portName)")
    }

    /// Debounces rapid Bluetooth A2DP negotiation events (~350 ms) before reactivating
    /// `AVAudioSession`, restarting `AVAudioEngine`, and seamlessly resuming playback.
    private func scheduleExternalRouteResume(reason: String) {
        routeResumeTask?.cancel()
        let resumePosition = elapsedTime
        routeResumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            guard !self.isCastActive, self.currentTrack != nil else { return }
            let outputStatus = self.sessionCoordinator.currentOutputStatus()
            let isActivelyPlaying = (self.playbackState == .playing || self.playbackState == .buffering)
            let shouldResumeFromDisconnect = AudioRouteChangePolicy.shouldAutoResume(
                pausedByDisconnectAt: self.routeDisconnectPausedAt,
                hasExternalOutput: outputStatus.hasExternalOutput
            )
            guard isActivelyPlaying || shouldResumeFromDisconnect else {
                if self.routeDisconnectPausedAt != nil {
                    if !AudioRouteChangePolicy.isWithinAutoResumeWindow(pausedByDisconnectAt: self.routeDisconnectPausedAt) {
                        self.routeDisconnectPausedAt = nil
                    }
                    AppLogger.shared.info(
                        "AudioEngine",
                        "Cancelled auto-resume after \(reason) — output is built-in/non-external ([\(outputStatus.routeDescription)]) or window expired"
                    )
                }
                return
            }

            let wasEngineStopped = !self.audioEngine.isRunning || self.needsEngineResyncAfterConfigChange
            self.needsEngineResyncAfterConfigChange = false
            self.routeDisconnectPausedAt = nil

            AppLogger.shared.info(
                "AudioEngine",
                "Auto-resuming playback after \(reason) at \(String(format: "%.1f", resumePosition))s (resync=\(wasEngineStopped))"
            )

            do {
                try self.sessionCoordinator.activate()
                if wasEngineStopped, self.queue.currentItem != nil, self.activeInputSource != nil {
                    // Hardware output format/sample rate changed or engine stopped -> restart decode loop at current position.
                    self.playbackState = .playing
                    await self.seek(to: max(0, self.elapsedTime))
                    if !self.audioEngine.isRunning {
                        self.audioEngine.prepare()
                        try self.audioEngine.start()
                        let running = self.audioEngine.isRunning
                        self.engineRunningBox.withLock { $0 = running }
                        self.playerNode.play()
                    }
                    self.syncNowPlaying(rate: Double(self.playbackRate))
                } else {
                    self.resume()
                }
            } catch {
                AppLogger.shared.error(
                    "AudioEngine",
                    "Auto-resume after \(reason) failed: \(error.localizedDescription)"
                )
            }
        }
    }

    private func loadAndPlay(item: QueueItem, startAt initialPosition: TimeInterval = 0) async {
        routeDisconnectPausedAt = nil
        routeResumeTask?.cancel()
        routeResumeTask = nil
        needsEngineResyncAfterConfigChange = false
        loadGeneration &+= 1
        let myGeneration = loadGeneration

        decodeCancelToken?.cancel()
        gaplessScheduler.invalidatePrepared()
        playerNode.stop()
        activeDecoder = nil
        activeInputSource?.close()
        activeInputSource = nil

        currentTrack = item.track
        activeArtworkImage = nil
        elapsedTime = max(0, initialPosition)
        seekOffsetSeconds = max(0, initialPosition)
        trackStartPlayerSampleTime = 0
        bufferProgress = 0
        duration = item.track.duration
        applyReplayGainToMixer()
        onTrackChanged?(item.track)

        // When casting to Chromecast, hand off directly to Cast without opening local decoding!
        if isCastActive {
            playbackState = .casted
            isCastPlaying = true
            AppLogger.shared.info("Cast", "Switching active Cast queue to '\(item.track.title)' (startPos=\(String(format: "%.1f", initialPosition))s)")
            await onCastLoadQueue?(max(0, initialPosition))
            return
        }

        playbackState = .loading

        AppLogger.shared.step(
            "AudioEngine",
            "Loading track: format=\(item.track.audioFormat) size=\(item.track.fileSize) ext=\((item.track.filePath as NSString).pathExtension)"
        )

        do {
            AppLogger.shared.step("AudioEngine", "Step 1: activating AVAudioSession")
            try sessionCoordinator.activate()

            let extLower = (item.track.filePath as NSString).pathExtension.lowercased()
            let fmtLower = item.track.audioFormat.lowercased()
            let isAPE = (extLower == "ape" || fmtLower == "ape")

            if isAPE {
                AppLogger.shared.step("AudioEngine", "Step 2 (APE): checking offline/APE local cache")
                var localAPEURL = await offlineCacheManager?.cachedFileURL(for: item.track)
                if localAPEURL == nil {
                    guard let provider = await providerResolver(item.track.serverID) else {
                        if loadGeneration == myGeneration {
                            playbackState = .error("無法連線到媒體伺服器，請檢查設定。")
                        }
                        return
                    }
                    localAPEURL = try await APELocalFileCache.shared.cachedOrDownload(
                        track: item.track,
                        provider: provider,
                        onProgress: { [weak self] progress in
                            guard let self, self.loadGeneration == myGeneration else { return }
                            self.bufferProgress = progress
                        }
                    )
                }
                guard let apeURL = localAPEURL, loadGeneration == myGeneration else { return }
                let canonical = self.canonicalFormat
                let track = item.track
                let decoder: any PCMTrackDecoder = try await withCheckedThrowingContinuation { continuation in
                    openQueue.async {
                        do {
                            let base = try SFBLocalTrackDecoder(url: apeURL, canonicalFormat: canonical)
                            let wrapped: any PCMTrackDecoder
                            if track.isCueTrack {
                                wrapped = try CueRangeTrackDecoder(
                                    underlying: base,
                                    startSeconds: track.effectiveCueStartTime,
                                    endSeconds: track.effectiveCueEndTime
                                )
                            } else {
                                wrapped = base
                            }
                            continuation.resume(returning: wrapped)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                guard loadGeneration == myGeneration else { return }
                if initialPosition > 0, decoder.supportsSeeking {
                    try? decoder.seek(toSeconds: initialPosition)
                }
                activeInputSource = nil
                activeDecoder = decoder
                bufferProgress = 1.0
                if decoder.durationSeconds > 0 {
                    duration = decoder.durationSeconds
                }
                if !audioEngine.isRunning {
                    try audioEngine.start()
                }
                let running = audioEngine.isRunning
                engineRunningBox.withLock { $0 = running }
                startLocalOnlyDecodeLoop(decoder: decoder, itemID: item.id)
                if !isCastActive {
                    playerNode.play()
                    playbackState = .playing
                    syncNowPlaying(rate: Double(playbackRate))
                } else {
                    playbackState = .casted
                }
                startProgressMonitor()
                AppLogger.shared.step("AudioEngine", "Step 8 (APE): playback started successfully")
                return
            }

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
                let isCompressedStream: Bool = {
                    let ext = (item.track.filePath as NSString).pathExtension.lowercased()
                    let fmt = item.track.audioFormat.lowercased()
                    let key = ext.isEmpty ? fmt : ext
                    return ["mp3", "m4a", "aac", "ogg", "opus", "wma"].contains(key)
                }()
                let streamConfig = BufferedRemoteInputSource.Configuration(
                    windowSize: isCompressedStream ? 6 * 1024 * 1024 : 8 * 1024 * 1024,
                    chunkSize: 512 * 1024,
                    lowWaterMark: isCompressedStream ? 4 * 1024 * 1024 : 5 * 1024 * 1024,
                    backwardHistorySize: 512 * 1024
                )
                let source = BufferedRemoteInputSource(
                    track: item.track,
                    provider: provider,
                    offlineCacheManager: offlineCacheManager,
                    configuration: streamConfig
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
            if initialPosition > 0, decoder.supportsSeeking {
                try? decoder.seek(toSeconds: initialPosition)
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
            startDecodeLoop(decoder: decoder, inputSource: inputSource, itemID: item.id)
            if !isCastActive {
                playerNode.play()
                playbackState = .playing
                AppLogger.shared.step("AudioEngine", "Step 7: syncing NowPlaying")
                syncNowPlaying(rate: Double(playbackRate))
                evaluateGaplessIfNeeded()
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
        let openQueue = self.openQueue
        let cache = self.offlineCacheManager
        return try await Self.makeDecoderStatic(
            for: track,
            inputSource: inputSource,
            canonicalFormat: canonical,
            offlineCacheManager: cache,
            openQueue: openQueue
        )
    }

    nonisolated private static func makeDecoderStatic(
        for track: Track,
        inputSource: BufferedRemoteInputSource,
        canonicalFormat: AVAudioFormat,
        offlineCacheManager: OfflineCacheManager?,
        openQueue: DispatchQueue
    ) async throws -> any PCMTrackDecoder {
        if let localURL = await offlineCacheManager?.cachedFileURL(for: track) {
            AppLogger.shared.step("AudioEngine", "Decoding from offline cache: \(localURL.lastPathComponent)")
            return try await withCheckedThrowingContinuation { continuation in
                openQueue.async {
                    do {
                        let base = try SFBLocalTrackDecoder(url: localURL, canonicalFormat: canonicalFormat)
                        let decoder: any PCMTrackDecoder
                        if track.isCueTrack {
                            decoder = try CueRangeTrackDecoder(
                                underlying: base,
                                startSeconds: track.effectiveCueStartTime,
                                endSeconds: track.effectiveCueEndTime
                            )
                        } else {
                            decoder = base
                        }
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
        AppLogger.shared.step("AudioEngine", "Opening RemoteStreamTrackDecoder on GCD queue (hint=\(hint), cue=\(track.isCueTrack))")
        return try await withCheckedThrowingContinuation { continuation in
            openQueue.async {
                do {
                    let base = try RemoteStreamTrackDecoder(
                        remoteSource: inputSource,
                        canonicalFormat: canonicalFormat,
                        fileTypeHint: hint
                    )
                    let decoder: any PCMTrackDecoder
                    if track.isCueTrack {
                        decoder = try CueRangeTrackDecoder(
                            underlying: base,
                            startSeconds: track.effectiveCueStartTime,
                            endSeconds: track.effectiveCueEndTime
                        )
                    } else {
                        decoder = base
                    }
                    continuation.resume(returning: decoder)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs continuous PCM decoding for local-file-backed decoders (such as cached `.ape` + CUE tracks).
    private func startLocalOnlyDecodeLoop(
        decoder: any PCMTrackDecoder,
        itemID: UUID
    ) {
        decodeCancelToken?.cancel()
        let token = DecodeCancelToken()
        decodeCancelToken = token

        let format = decoder.outputFormat
        let frameCapacity: AVAudioFrameCount = 8192
        let playerNode = self.playerNode
        let engineRunningBox = self.engineRunningBox

        decodeQueue.async { [weak self] in
            let gate = InFlightBufferGate(limit: 4)
            var totalDecoded: AVAudioFramePosition = 0
            var didEmitError: String?

            while !token.isCancelled {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
                    didEmitError = "無法建立音訊緩衝區。"
                    break
                }
                do {
                    try decoder.decode(into: buffer)
                } catch {
                    didEmitError = error.localizedDescription
                    AppLogger.shared.error("AudioEngine", "Local decode error: \(error.localizedDescription)")
                    break
                }
                if buffer.frameLength == 0 {
                    break
                }
                totalDecoded += AVAudioFramePosition(buffer.frameLength)
                guard gate.waitForSlot(isCancelled: { token.isCancelled }) else { break }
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
                } else if totalDecoded == 0 {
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

    /// Runs continuous sample-accurate PCM decoding on `decodeQueue`.
    /// Uses 1-buffer lookahead + synchronous `PreparedNextDecoderBox` handoff so when Track A
    /// hits EOF, Track B's sample 0 is scheduled directly behind Track A's final sample on the
    /// exact same running `AVAudioPlayerNode` with 0.000 ms gap.
    private func startDecodeLoop(
        decoder initialDecoder: any PCMTrackDecoder,
        inputSource initialInputSource: BufferedRemoteInputSource,
        itemID initialItemID: UUID
    ) {
        decodeCancelToken?.cancel()
        let token = DecodeCancelToken()
        decodeCancelToken = token

        let format = initialDecoder.outputFormat
        let frameCapacity: AVAudioFrameCount = 8192
        let playerNode = self.playerNode
        let engineRunningBox = self.engineRunningBox
        let nextDecoderBox = self.gaplessScheduler.nextDecoderBox

        decodeQueue.async { [weak self] in
            let gate = InFlightBufferGate(limit: 4)
            var currentItemID = initialItemID
            var currentDecoder: any PCMTrackDecoder = initialDecoder
            var currentInputSource: BufferedRemoteInputSource = initialInputSource
            var currentTrackStartSampleTime: AVAudioFramePosition = 0
            var currentTrackFramesDecoded: AVAudioFramePosition = 0
            var loggedFirstBuffer = false
            var pendingBuffer: AVAudioPCMBuffer?
            var didEmitError: String?

            while !token.isCancelled {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
                    didEmitError = "無法建立音訊緩衝區。"
                    break
                }
                do {
                    try currentDecoder.decode(into: buffer)
                } catch {
                    didEmitError = error.localizedDescription
                    AppLogger.shared.error("AudioEngine", "Decode loop error: \(error.localizedDescription)")
                    break
                }

                if buffer.frameLength == 0 {
                    // Exact EOF of current track. Check synchronously if the next track's decoder is ready!
                    if let nextEntry = nextDecoderBox.consumeIfMatching(sourceItemID: currentItemID) {
                        let nextStartSample = currentTrackStartSampleTime + currentTrackFramesDecoded
                        let prevTrackFrames = currentTrackFramesDecoded
                        let nextItemID = nextEntry.queueItemID
                        let nextTrack = nextEntry.track
                        let nextSource = nextEntry.inputSource
                        let nextDecoder = nextEntry.decoder

                        AppLogger.shared.info(
                            "Gapless",
                            "Zero-gap handoff queued: prevFrames=\(prevTrackFrames) nextStartSample=\(nextStartSample) format=\(nextTrack.audioFormat)"
                        )

                        // Schedule Track A's final buffer with an exact completion callback that flips
                        // UI / NowPlaying / ReplayGain metadata at the exact nanosecond Track B begins.
                        if let finalBuf = pendingBuffer {
                            pendingBuffer = nil
                            guard gate.waitForSlot(isCancelled: { token.isCancelled }) else { break }
                            guard !token.isCancelled, engineRunningBox.withLock({ $0 }) else {
                                gate.releaseSlot()
                                break
                            }
                            playerNode.scheduleBuffer(finalBuf) {
                                gate.releaseSlot()
                                guard !token.isCancelled else { return }
                                Task { @MainActor [weak self] in
                                    guard !token.isCancelled else { return }
                                    self?.handleGaplessBoundaryReached(
                                        queueItemID: nextItemID,
                                        track: nextTrack,
                                        inputSource: nextSource,
                                        decoder: nextDecoder,
                                        startSampleTime: nextStartSample
                                    )
                                }
                            }
                        } else {
                            Task { @MainActor [weak self] in
                                guard !token.isCancelled else { return }
                                self?.handleGaplessBoundaryReached(
                                    queueItemID: nextItemID,
                                    track: nextTrack,
                                    inputSource: nextSource,
                                    decoder: nextDecoder,
                                    startSampleTime: nextStartSample
                                )
                            }
                        }

                        // Immediately continue loop on the next track's decoder with zero pause!
                        currentItemID = nextItemID
                        currentDecoder = nextDecoder
                        currentInputSource = nextSource
                        currentTrackStartSampleTime = nextStartSample
                        currentTrackFramesDecoded = 0
                        loggedFirstBuffer = false
                        // Keep strong ref alive until overwritten.
                        _ = currentInputSource
                        continue
                    }

                    // No pre-opened next decoder ready; flush last buffer and fall back cleanly.
                    if let finalBuf = pendingBuffer {
                        pendingBuffer = nil
                        if gate.waitForSlot(isCancelled: { token.isCancelled }),
                           !token.isCancelled,
                           engineRunningBox.withLock({ $0 }) {
                            playerNode.scheduleBuffer(finalBuf) {
                                gate.releaseSlot()
                            }
                        } else {
                            gate.releaseSlot()
                        }
                    }
                    break
                }

                // Valid decoded PCM frames arrived.
                currentTrackFramesDecoded += AVAudioFramePosition(buffer.frameLength)
                if !loggedFirstBuffer {
                    loggedFirstBuffer = true
                    AppLogger.shared.step(
                        "AudioEngine",
                        "First decoded buffer: frames=\(buffer.frameLength) sr=\(Int(format.sampleRate)) ch=\(format.channelCount)"
                    )
                }

                // Schedule the previously held buffer now that we know it isn't the final EOF buffer.
                if let readyBuf = pendingBuffer {
                    guard gate.waitForSlot(isCancelled: { token.isCancelled }) else { break }
                    guard !token.isCancelled, engineRunningBox.withLock({ $0 }) else {
                        gate.releaseSlot()
                        break
                    }
                    playerNode.scheduleBuffer(readyBuf) {
                        gate.releaseSlot()
                    }
                }
                pendingBuffer = buffer
            }

            if !token.isCancelled {
                if let leftover = pendingBuffer,
                   didEmitError == nil,
                   gate.waitForSlot(isCancelled: { token.isCancelled }),
                   !token.isCancelled,
                   engineRunningBox.withLock({ $0 }) {
                    playerNode.scheduleBuffer(leftover) {
                        gate.releaseSlot()
                    }
                }
                gate.waitUntilDrained(timeoutSeconds: 3.0)
                let finishedItemID = currentItemID
                let totalDecoded = currentTrackFramesDecoded
                if let errMessage = didEmitError {
                    Task { @MainActor [weak self] in
                        guard let self, self.queue.currentItem?.id == finishedItemID else { return }
                        self.playbackState = .error(errMessage)
                    }
                } else if totalDecoded == 0 {
                    AppLogger.shared.error("AudioEngine", "Decoder returned 0 frames without error — halting instead of auto-skipping queue.")
                    Task { @MainActor [weak self] in
                        guard let self, self.queue.currentItem?.id == finishedItemID else { return }
                        self.playbackState = .error("解碼器未輸出音訊資料 (0 frames)")
                    }
                } else {
                    Task { @MainActor [weak self] in
                        await self?.handleTrackDecodeCompleted(for: finishedItemID)
                    }
                }
            }
        }
    }

    private func handleGaplessBoundaryReached(
        queueItemID: UUID,
        track: Track,
        inputSource: BufferedRemoteInputSource,
        decoder: any PCMTrackDecoder,
        startSampleTime: AVAudioFramePosition
    ) {
        guard !isCastActive else { return }
        // Advance the queue safely; if user manually jumped elsewhere in the meantime, ignore.
        if queue.currentItem?.id != queueItemID {
            _ = queue.advanceToNext(forAutoAdvance: true)
        }
        gaplessScheduler.acknowledgeBoxConsumed(queueItemID: queueItemID)

        activeInputSource = inputSource
        activeDecoder = decoder
        currentTrack = track
        activeArtworkImage = nil
        seekOffsetSeconds = 0
        trackStartPlayerSampleTime = startSampleTime
        elapsedTime = 0
        bufferProgress = 0
        duration = decoder.durationSeconds > 0 ? decoder.durationSeconds : track.duration
        playbackState = .playing
        applyReplayGainToMixer()
        onTrackChanged?(track)
        syncNowPlaying(rate: Double(playbackRate))
        evaluateGaplessIfNeeded()
        AppLogger.shared.info("Gapless", "Seamless boundary reached for '\(track.title)' (startSample=\(startSampleTime))")
    }

    private func handleTrackDecodeCompleted(for itemID: UUID) async {
        guard !isCastActive, queue.currentItem?.id == itemID else { return }
        guard let nextItem = queue.advanceToNext(forAutoAdvance: true) else {
            stop()
            return
        }
        await loadAndPlay(item: nextItem)
    }

    private func evaluateGaplessIfNeeded() {
        guard !isCastActive, playbackState == .playing else { return }
        if let nextTrack = queue.peekNextItem(forAutoAdvance: true)?.track,
           nextTrack.filePath.lowercased().hasSuffix(".ape") || nextTrack.audioFormat.lowercased() == "ape" {
            return
        }
        let canonical = self.canonicalFormat
        let openQueue = self.openQueue
        let cache = self.offlineCacheManager
        gaplessScheduler.evaluatePrebufferWithDecoder(
            elapsed: elapsedTime,
            duration: duration,
            queue: queue,
            prebufferLeadSeconds: 25.0,
            providerResolver: providerResolver,
            offlineCacheManager: cache,
            decoderFactory: { track, source in
                try await Self.makeDecoderStatic(
                    for: track,
                    inputSource: source,
                    canonicalFormat: canonical,
                    offlineCacheManager: cache,
                    openQueue: openQueue
                )
            }
        )
    }

    private func startProgressMonitor() {
        progressTimer?.cancel()
        progressTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                guard !self.isCastActive else { continue }
                if let source = self.activeInputSource, source.totalLength > 0 {
                    let bufferedEnd = source.currentOffset + Int64(source.bufferedBytes)
                    self.bufferProgress = min(1.0, max(0.0, Double(bufferedEnd) / Double(source.totalLength)))
                }
                if self.playbackState == .playing,
                   self.audioEngine.isRunning,
                   let nodeTime = self.playerNode.lastRenderTime,
                   let playerTime = self.playerNode.playerTime(forNodeTime: nodeTime),
                   playerTime.sampleTime >= 0 {
                    let relativeSamples = max(0, playerTime.sampleTime - self.trackStartPlayerSampleTime)
                    let current = self.seekOffsetSeconds + (Double(relativeSamples) / max(1, playerTime.sampleRate))
                    self.elapsedTime = max(0, current)
                    self.evaluateGaplessIfNeeded()
                    let now = Date()
                    if now.timeIntervalSince(self.lastPeriodicNowPlayingSyncAt) >= 5.0 {
                        self.syncNowPlaying(rate: Double(self.playbackRate))
                    }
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
        lastPeriodicNowPlayingSyncAt = Date()
        nowPlayingBridge.updateNowPlaying(
            track: currentTrack,
            elapsedTime: elapsedTime,
            duration: duration,
            playbackRate: rate,
            artworkImage: activeArtworkImage
        )
    }
}

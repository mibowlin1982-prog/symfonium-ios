import Core
import Foundation
import os
@_exported import RemoteProviders

/// Seekable, read-ahead streaming input source bridging `RemoteMediaProvider.readRange`
/// into a pre-allocated `RingBuffer` with local-first `OfflineCacheManager` lookup and
/// optional sequential write-through caching.
public final class BufferedRemoteInputSource: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Rolling in-memory read-ahead window size in bytes (default: 4 MB).
        public var windowSize: Int
        /// Size of each `RemoteMediaProvider.readRange` request in bytes (default: 256 KB).
        public var chunkSize: Int
        /// Buffer fill threshold below which prefetching resumes (default: 50% of windowSize).
        public var lowWaterMark: Int
        /// Maximum already-read bytes retained behind the read cursor for zero-HTTP small backward seeks (default: 512 KB).
        public var backwardHistorySize: Int
        /// Task priority for active playback prefetching (highest priority over background scanning).
        public var taskPriority: TaskPriority
        /// When `true` and playing sequentially from offset 0, writes streamed bytes to `OfflineCacheManager`.
        public var writeThroughToOfflineCache: Bool

        public init(
            windowSize: Int = 4 * 1024 * 1024,
            chunkSize: Int = 256 * 1024,
            lowWaterMark: Int? = nil,
            backwardHistorySize: Int = 512 * 1024,
            taskPriority: TaskPriority = .userInitiated,
            writeThroughToOfflineCache: Bool = false
        ) {
            let clampedWindow = max(64 * 1024, windowSize)
            let clampedChunk = max(16 * 1024, min(chunkSize, clampedWindow))
            self.windowSize = clampedWindow
            self.chunkSize = clampedChunk
            self.lowWaterMark = min(clampedWindow, max(16 * 1024, lowWaterMark ?? (clampedWindow / 2)))
            self.backwardHistorySize = max(0, backwardHistorySize)
            self.taskPriority = taskPriority
            self.writeThroughToOfflineCache = writeThroughToOfflineCache
        }
    }

    private enum SourceMode {
        case unopened
        case localDisk(URL, FileHandle)
        case remoteStreaming
        case closed
    }

    private struct State {
        var mode: SourceMode = .unopened
        var totalLength: Int64 = 0
        var readOffset: Int64 = 0
        var prefetchOffset: Int64 = 0
        var generation: UInt64 = 0
        var prefetchTask: Task<Void, Never>?
        var isPrefetching: Bool = false
        var lastError: Error?
        var writeThroughTempURL: URL?
        var writeThroughHandle: FileHandle?
        var writeThroughOffset: Int64 = 0
        var writeThroughEligible: Bool = false
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    public let track: Track
    public let configuration: Configuration

    private let provider: any RemoteMediaProvider
    private let offlineCacheManager: OfflineCacheManager?
    private let ringBuffer: RingBuffer
    private let state: OSAllocatedUnfairLock<State>

    public init(
        track: Track,
        provider: any RemoteMediaProvider,
        offlineCacheManager: OfflineCacheManager? = nil,
        configuration: Configuration = Configuration()
    ) {
        self.track = track
        self.provider = provider
        self.offlineCacheManager = offlineCacheManager
        self.configuration = configuration
        // Cap retained backward history so prefetch always keeps ample forward room and cannot deadlock.
        let maxAllowedHistory = max(0, configuration.windowSize - configuration.chunkSize)
        let resolvedHistory = min(
            configuration.backwardHistorySize,
            min(configuration.windowSize / 4, maxAllowedHistory)
        )
        self.ringBuffer = RingBuffer(capacity: configuration.windowSize, maxRetainedHistory: resolvedHistory)
        self.state = OSAllocatedUnfairLock(initialState: State())
    }

    deinit {
        close()
    }

    // MARK: - Observable State

    /// Current logical byte offset of the consumer in the audio stream.
    public var currentOffset: Int64 {
        state.withLock { $0.readOffset }
    }

    /// Total byte length of the track, available after `open()`.
    public var totalLength: Int64 {
        state.withLock { $0.totalLength }
    }

    /// Number of bytes currently buffered in the in-memory ring buffer.
    public var bufferedBytes: Int {
        ringBuffer.availableBytes
    }

    /// Number of recently read bytes currently retained behind `currentOffset` for zero-HTTP rewind.
    public var historyBytes: Int {
        ringBuffer.historyBytes
    }

    /// `true` if `open()` resolved to an offline-cached file on local disk.
    public var isUsingLocalCache: Bool {
        state.withLock {
            if case .localDisk = $0.mode { return true }
            return false
        }
    }

    /// `true` when the consumer has reached the end of the file or stream.
    public var isAtEOF: Bool {
        state.withLock { state in
            switch state.mode {
            case .localDisk:
                return state.readOffset >= state.totalLength && state.totalLength > 0
            case .remoteStreaming:
                if state.totalLength > 0 && state.readOffset >= state.totalLength {
                    return true
                }
                return ringBuffer.isEOF && ringBuffer.isEmpty
            case .unopened, .closed:
                return false
            }
        }
    }

    /// `true` after `close()` has been called.
    public var isClosed: Bool {
        state.withLock {
            if case .closed = $0.mode { return true }
            return false
        }
    }

    /// Last asynchronous prefetch error encountered, if any.
    public var lastError: Error? {
        state.withLock { $0.lastError }
    }

    // MARK: - Lifecycle

    /// Opens the input source. Checks `OfflineCacheManager` first and plays from local disk
    /// without network I/O if cached; otherwise resolves remote size and starts read-ahead prefetching.
    public func open() async throws {
        let alreadyOpen = state.withLock { state -> Bool in
            switch state.mode {
            case .localDisk, .remoteStreaming:
                return true
            case .unopened, .closed:
                return false
            }
        }
        guard !alreadyOpen else { return }

        if let cache = offlineCacheManager, let localURL = await cache.cachedFileURL(for: track) {
            let handle = try FileHandle(forReadingFrom: localURL)
            let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
            let diskSize = (attrs[.size] as? NSNumber)?.int64Value ?? track.fileSize

            state.withLock { state in
                state.mode = .localDisk(localURL, handle)
                state.totalLength = diskSize
                state.readOffset = 0
                state.prefetchOffset = diskSize
                state.lastError = nil
            }
            return
        }

        let resolvedLength: Int64
        if track.fileSize > 0 {
            resolvedLength = track.fileSize
        } else {
            let entry = try await provider.stat(path: track.filePath)
            resolvedLength = entry.size ?? 0
        }

        var tempURL: URL?
        var writeHandle: FileHandle?
        if configuration.writeThroughToOfflineCache, let cache = offlineCacheManager {
            let staging = await cache.temporaryStagingURL(for: track)
            FileManager.default.createFile(atPath: staging.path, contents: nil)
            if let handle = try? FileHandle(forWritingTo: staging) {
                tempURL = staging
                writeHandle = handle
            }
        }

        ringBuffer.reset()

        let resolvedTempURL = tempURL
        let resolvedWriteHandle = writeHandle

        state.withLock { state in
            state.mode = .remoteStreaming
            state.totalLength = resolvedLength
            state.readOffset = 0
            state.prefetchOffset = 0
            state.lastError = nil
            state.writeThroughTempURL = resolvedTempURL
            state.writeThroughHandle = resolvedWriteHandle
            state.writeThroughOffset = 0
            state.writeThroughEligible = (resolvedWriteHandle != nil)
        }

        startPrefetchLoop(fromOffset: 0)
    }

    /// Closes the input source, cancels any active prefetch task, and releases file handles.
    public func close() {
        let (task, localHandle, writeHandle, tempURL, waiters) = state.withLock { state -> (
            Task<Void, Never>?,
            FileHandle?,
            FileHandle?,
            URL?,
            [CheckedContinuation<Void, Never>]
        ) in
            let oldTask = state.prefetchTask
            state.prefetchTask = nil
            state.isPrefetching = false
            state.generation &+= 1

            var diskHandle: FileHandle?
            if case .localDisk(_, let handle) = state.mode {
                diskHandle = handle
            }
            state.mode = .closed

            let wHandle = state.writeThroughHandle
            let wTemp = state.writeThroughTempURL
            state.writeThroughHandle = nil
            state.writeThroughTempURL = nil
            state.writeThroughEligible = false

            let pending = Array(state.waiters.values)
            state.waiters.removeAll()
            return (oldTask, diskHandle, wHandle, wTemp, pending)
        }

        task?.cancel()
        try? localHandle?.close()
        try? writeHandle?.close()
        if let tempURL {
            try? FileManager.default.removeItem(at: tempURL)
        }
        for continuation in waiters {
            continuation.resume()
        }
    }

    // MARK: - Seeking

    /// Instantly seeks to `offset`, cancelling any stale prefetch task and issuing a new
    /// `readRange` from `offset` (or seeking the local file handle if offline-cached).
    public func seek(toOffset offset: Int64) async throws {
        guard offset >= 0 else {
            throw RemoteProviderError.invalidRange(offset: offset, length: 0)
        }

        enum SeekPlan {
            case invalidState
            case outOfBounds(totalLength: Int64)
            case localDisk(FileHandle)
            case inBuffer(waiters: [CheckedContinuation<Void, Never>])
            case remote(oldTask: Task<Void, Never>?, writeHandle: FileHandle?, tempURL: URL?, waiters: [CheckedContinuation<Void, Never>])
        }

        let plan = state.withLock { state -> SeekPlan in
            if state.totalLength > 0 && offset > state.totalLength {
                return .outOfBounds(totalLength: state.totalLength)
            }

            switch state.mode {
            case .unopened, .closed:
                return .invalidState
            case .localDisk(_, let handle):
                state.readOffset = offset
                return .localDisk(handle)
            case .remoteStreaming:
                // Fast-path 1: forward seek inside already-buffered window (including exact boundary)
                // avoids cancelling prefetch or issuing a new HTTP range request.
                if offset >= state.readOffset {
                    let delta = offset - state.readOffset
                    if delta == 0 {
                        return .inBuffer(waiters: [])
                    }
                    if delta <= Int64(ringBuffer.availableBytes) {
                        ringBuffer.skip(count: Int(delta))
                        state.readOffset = offset
                        let pending = Array(state.waiters.values)
                        state.waiters.removeAll()
                        return .inBuffer(waiters: pending)
                    }
                } else {
                    // Fast-path 2: small backward seek inside retained ring-buffer history (e.g. MP3 sliding
                    // window / frame header re-reads) rewinds in O(1) without cancelling prefetch or wiping RAM.
                    let backDelta = state.readOffset - offset
                    if backDelta <= Int64(ringBuffer.historyBytes) {
                        let rewound = ringBuffer.rewind(count: Int(backDelta))
                        if rewound == Int(backDelta) {
                            state.readOffset = offset
                            let pending = Array(state.waiters.values)
                            state.waiters.removeAll()
                            return .inBuffer(waiters: pending)
                        }
                    }
                }
                let oldTask = state.prefetchTask
                state.prefetchTask = nil
                state.isPrefetching = false
                state.generation &+= 1
                state.readOffset = offset
                state.prefetchOffset = offset
                state.lastError = nil

                // Non-sequential seek invalidates write-through caching for this stream.
                let wHandle = state.writeThroughHandle
                let wTemp = state.writeThroughTempURL
                if offset != state.writeThroughOffset {
                    state.writeThroughHandle = nil
                    state.writeThroughTempURL = nil
                    state.writeThroughEligible = false
                }

                let pending = Array(state.waiters.values)
                state.waiters.removeAll()
                return .remote(
                    oldTask: oldTask,
                    writeHandle: offset != state.writeThroughOffset ? wHandle : nil,
                    tempURL: offset != state.writeThroughOffset ? wTemp : nil,
                    waiters: pending
                )
            }
        }

        switch plan {
        case .invalidState:
            throw RemoteProviderError.connectionFailed("BufferedRemoteInputSource is not open.")
        case .outOfBounds(let total):
            throw RemoteProviderError.invalidRange(offset: offset, length: Int(max(0, total)))
        case .localDisk(let handle):
            try handle.seek(toOffset: UInt64(offset))
        case .inBuffer(let waiters):
            for continuation in waiters {
                continuation.resume()
            }
            if ringBuffer.availableBytes < configuration.lowWaterMark {
                ensurePrefetchRunning()
            }
        case .remote(let oldTask, let writeHandle, let tempURL, let waiters):
            oldTask?.cancel()
            ringBuffer.reset()
            try? writeHandle?.close()
            if let tempURL {
                try? FileManager.default.removeItem(at: tempURL)
            }
            for continuation in waiters {
                continuation.resume()
            }
            startPrefetchLoop(fromOffset: offset)
        }
    }

    // MARK: - Reading

    /// Non-blocking synchronous read into `destination`, safe for audio render threads when
    /// streaming from the in-memory `RingBuffer`.
    @discardableResult
    public func read(into destination: UnsafeMutableRawPointer, count requestedCount: Int) -> Int {
        guard requestedCount > 0 else { return 0 }

        enum ReadMode {
            case unavailable
            case localDisk(FileHandle)
            case remote
        }

        let mode = state.withLock { state -> ReadMode in
            switch state.mode {
            case .localDisk(_, let handle):
                return .localDisk(handle)
            case .remoteStreaming:
                return .remote
            case .unopened, .closed:
                return .unavailable
            }
        }

        switch mode {
        case .unavailable:
            return 0
        case .localDisk(let handle):
            guard let data = try? handle.read(upToCount: requestedCount), !data.isEmpty else {
                return 0
            }
            data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    destination.copyMemory(from: base, byteCount: raw.count)
                }
            }
            state.withLock { $0.readOffset += Int64(data.count) }
            return data.count
        case .remote:
            let bytesRead = ringBuffer.read(into: destination, count: requestedCount)
            if bytesRead > 0 {
                state.withLock { $0.readOffset += Int64(bytesRead) }
                resumeWaiters()
            }
            if ringBuffer.availableBytes < configuration.lowWaterMark {
                ensurePrefetchRunning()
            }
            return bytesRead
        }
    }

    /// Non-blocking synchronous read returning `Data`.
    public func readData(maxLength: Int) -> Data {
        guard maxLength > 0 else { return Data() }
        var data = Data(count: maxLength)
        let bytesRead = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return read(into: base, count: maxLength)
        }
        if bytesRead < maxLength {
            data.removeSubrange(bytesRead..<maxLength)
        }
        return data
    }

    /// Asynchronous read that waits for buffered data if the ring buffer is currently refilling.
    public func readAsync(count requestedCount: Int) async throws -> Data {
        guard requestedCount > 0 else { return Data() }

        while true {
            try Task.checkCancellation()

            let immediate = readData(maxLength: requestedCount)
            if !immediate.isEmpty {
                return immediate
            }

            if let error = lastError {
                throw error
            }

            if isAtEOF {
                return Data()
            }

            let isClosed = state.withLock {
                if case .closed = $0.mode { return true }
                if case .unopened = $0.mode { return true }
                return false
            }
            if isClosed {
                return Data()
            }

            ensurePrefetchRunning()
            await waitForBufferChange { state in
                guard case .remoteStreaming = state.mode else { return false }
                if state.lastError != nil { return false }
                if state.totalLength > 0 && state.readOffset >= state.totalLength { return false }
                return ringBuffer.availableBytes == 0 && !ringBuffer.isEOF
            }
        }
    }

    // MARK: - Prefetch Engine

    private func ensurePrefetchRunning() {
        let offsetToStart = state.withLock { state -> Int64? in
            guard case .remoteStreaming = state.mode,
                  !state.isPrefetching,
                  !ringBuffer.isEOF else {
                return nil
            }
            if state.totalLength > 0 && state.prefetchOffset >= state.totalLength {
                return nil
            }
            return state.prefetchOffset
        }

        if let offsetToStart {
            startPrefetchLoop(fromOffset: offsetToStart)
        }
    }

    private func startPrefetchLoop(fromOffset startOffset: Int64) {
        let generationAndTask: (UInt64, Task<Void, Never>?) = state.withLock { state in
            guard case .remoteStreaming = state.mode else {
                return (state.generation, nil)
            }
            let old = state.prefetchTask
            state.generation &+= 1
            let gen = state.generation
            state.isPrefetching = true
            state.prefetchOffset = startOffset
            return (gen, old)
        }

        generationAndTask.1?.cancel()
        let generation = generationAndTask.0

        let task = Task(priority: configuration.taskPriority) { [weak self] in
            guard let self else { return }
            await self.runPrefetchLoop(startingAt: startOffset, generation: generation)
        }

        state.withLock { state in
            if state.generation == generation {
                state.prefetchTask = task
            } else {
                task.cancel()
            }
        }
    }

    private func runPrefetchLoop(startingAt startOffset: Int64, generation: UInt64) async {
        var nextOffset = startOffset
        var chunkIndex = 0
        let usableCapacity = max(16 * 1024, configuration.windowSize - ringBuffer.maxRetainedHistory)
        let minFreeNeeded = min(configuration.chunkSize, usableCapacity / 2)

        while !Task.isCancelled {
            let offsetSnapshot = nextOffset
            let shouldContinue = state.withLock { state -> Bool in
                guard case .remoteStreaming = state.mode, state.generation == generation else {
                    return false
                }
                if state.totalLength > 0 && offsetSnapshot >= state.totalLength {
                    return false
                }
                return true
            }
            guard shouldContinue else { break }

            // Wait if ring buffer has less than one chunk of free space.
            while ringBuffer.freeSpace < minFreeNeeded {
                if Task.isCancelled { return }
                let stillValid = state.withLock { $0.generation == generation }
                if !stillValid { return }
                await waitForBufferChange { state in
                    guard case .remoteStreaming = state.mode, state.generation == generation else { return false }
                    return ringBuffer.freeSpace < minFreeNeeded
                }
            }

            // Slow-start chunk ramp keeps initial track open snappy while maximizing cellular efficiency afterward.
            let targetChunkSize: Int
            if chunkIndex == 0 {
                targetChunkSize = min(configuration.chunkSize, 64 * 1024)
            } else if chunkIndex == 1 {
                targetChunkSize = min(configuration.chunkSize, 128 * 1024)
            } else {
                targetChunkSize = configuration.chunkSize
            }
            let remaining: Int
            let knownTotal = state.withLock { $0.totalLength }
            if knownTotal > 0 {
                remaining = Int(min(Int64(targetChunkSize), knownTotal - nextOffset))
            } else {
                remaining = targetChunkSize
            }
            chunkIndex += 1

            if remaining <= 0 {
                break
            }

            do {
                let chunk = try await provider.readRange(
                    path: track.filePath,
                    offset: nextOffset,
                    length: remaining
                )

                if Task.isCancelled { return }

                let stillCurrent = state.withLock { $0.generation == generation }
                guard stillCurrent else { return }

                if chunk.isEmpty {
                    ringBuffer.markEOF()
                    await finalizeWriteThroughIfComplete(generation: generation)
                    break
                }

                if nextOffset == startOffset {
                    AppLogger.shared.step("Streaming", "prefetch first chunk bytes=\(chunk.count) offset=\(nextOffset) total=\(knownTotal)")
                }

                // Write full chunk into ring buffer, waiting for space if needed.
                var writtenTotal = 0
                while writtenTotal < chunk.count {
                    if Task.isCancelled { return }
                    let valid = state.withLock { $0.generation == generation }
                    if !valid { return }

                    let slice = chunk.subdata(in: writtenTotal..<chunk.count)
                    let written = ringBuffer.write(slice)
                    writtenTotal += written

                    if written > 0 {
                        resumeWaiters()
                    }
                    if writtenTotal < chunk.count {
                        await waitForBufferChange { state in
                            guard case .remoteStreaming = state.mode, state.generation == generation else { return false }
                            return ringBuffer.freeSpace == 0
                        }
                    }
                }

                appendToWriteThroughIfEligible(chunk, at: nextOffset, generation: generation)
                nextOffset += Int64(chunk.count)
                let updatedPrefetchOffset = nextOffset

                state.withLock { state in
                    if state.generation == generation {
                        state.prefetchOffset = updatedPrefetchOffset
                    }
                }

                if knownTotal > 0 && nextOffset >= knownTotal {
                    ringBuffer.markEOF()
                    await finalizeWriteThroughIfComplete(generation: generation)
                    break
                } else if knownTotal == 0 && chunk.count < remaining {
                    ringBuffer.markEOF()
                    await finalizeWriteThroughIfComplete(generation: generation)
                    break
                }
            } catch is CancellationError {
                return
            } catch {
                AppLogger.shared.error("Streaming", "Prefetch failed at offset=\(nextOffset) len=\(remaining) fmt=\(track.audioFormat): \(error.localizedDescription)")
                state.withLock { state in
                    if state.generation == generation {
                        state.lastError = error
                        state.isPrefetching = false
                    }
                }
                resumeWaiters()
                return
            }
        }

        state.withLock { state in
            if state.generation == generation {
                state.isPrefetching = false
            }
        }
        resumeWaiters()
    }

    private func appendToWriteThroughIfEligible(_ data: Data, at offset: Int64, generation: UInt64) {
        state.withLock { state in
            guard state.generation == generation,
                  state.writeThroughEligible,
                  offset == state.writeThroughOffset,
                  let handle = state.writeThroughHandle else {
                return
            }
            do {
                try handle.write(contentsOf: data)
                state.writeThroughOffset += Int64(data.count)
            } catch {
                try? handle.close()
                state.writeThroughHandle = nil
                if let temp = state.writeThroughTempURL {
                    try? FileManager.default.removeItem(at: temp)
                }
                state.writeThroughTempURL = nil
                state.writeThroughEligible = false
            }
        }
    }

    private func finalizeWriteThroughIfComplete(generation: UInt64) async {
        let staging: (URL, FileHandle)? = state.withLock { state in
            guard state.generation == generation,
                  state.writeThroughEligible,
                  let tempURL = state.writeThroughTempURL,
                  let handle = state.writeThroughHandle else {
                return nil
            }
            state.writeThroughTempURL = nil
            state.writeThroughHandle = nil
            state.writeThroughEligible = false
            return (tempURL, handle)
        }

        guard let (tempURL, handle) = staging else { return }
        try? handle.close()
        if let cache = offlineCacheManager {
            _ = try? await cache.commitTemporaryFile(at: tempURL, for: track)
        } else {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    private func waitForBufferChange(while shouldWait: @Sendable (State) -> Bool) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeImmediately = state.withLock { state -> Bool in
                    if Task.isCancelled || !shouldWait(state) {
                        return true
                    }
                    state.waiters[id] = continuation
                    return false
                }
                if resumeImmediately {
                    continuation.resume()
                }
            }
        } onCancel: {
            let cont = state.withLock { state -> CheckedContinuation<Void, Never>? in
                state.waiters.removeValue(forKey: id)
            }
            cont?.resume()
        }
    }

    private func resumeWaiters() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            let all = Array(state.waiters.values)
            state.waiters.removeAll()
            return all
        }
        for continuation in waiters {
            continuation.resume()
        }
    }
}

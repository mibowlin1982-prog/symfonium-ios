import Core
import Foundation
import os
import XCTest
@testable import AudioEngine

final class StreamingBufferTests: XCTestCase {

    // MARK: - RingBuffer Tests

    func testRingBufferWriteReadAndWrapAround() {
        let ring = RingBuffer(capacity: 8)
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.freeSpace, 8)

        let firstWrite = Data([1, 2, 3, 4, 5, 6])
        XCTAssertEqual(ring.write(firstWrite), 6)
        XCTAssertEqual(ring.availableBytes, 6)
        XCTAssertEqual(ring.freeSpace, 2)

        // Read 4 bytes so head advances to index 4.
        let firstRead = ring.readData(count: 4)
        XCTAssertEqual(firstRead, Data([1, 2, 3, 4]))
        XCTAssertEqual(ring.availableBytes, 2)
        XCTAssertEqual(ring.freeSpace, 6)

        // Write 5 bytes to force wrap-around (2 bytes at tail 6..7, 3 bytes at 0..2).
        let secondWrite = Data([7, 8, 9, 10, 11])
        XCTAssertEqual(ring.write(secondWrite), 5)
        XCTAssertEqual(ring.availableBytes, 7)

        // Read all 7 bytes across the wrap boundary.
        let wrappedRead = ring.readData(count: 7)
        XCTAssertEqual(wrappedRead, Data([5, 6, 7, 8, 9, 10, 11]))
        XCTAssertTrue(ring.isEmpty)
        XCTAssertEqual(ring.freeSpace, 8)
    }

    func testRingBufferCapacityCapAndReset() {
        let ring = RingBuffer(capacity: 4)
        let oversized = Data([10, 20, 30, 40, 50, 60])
        XCTAssertEqual(ring.write(oversized), 4)
        XCTAssertTrue(ring.isFull)

        ring.markEOF()
        XCTAssertTrue(ring.isEOF)

        ring.reset()
        XCTAssertTrue(ring.isEmpty)
        XCTAssertFalse(ring.isEOF)
        XCTAssertEqual(ring.freeSpace, 4)
    }

    func testRingBufferRenderThreadRawPointerRead() {
        let ring = RingBuffer(capacity: 16)
        let payload = Data(0..<12)
        XCTAssertEqual(ring.write(payload), 12)

        let rawDestination = UnsafeMutableRawPointer.allocate(byteCount: 12, alignment: 1)
        defer { rawDestination.deallocate() }

        let readCount = ring.read(into: rawDestination, count: 12)
        XCTAssertEqual(readCount, 12)
        let result = Data(bytes: rawDestination, count: 12)
        XCTAssertEqual(result, payload)
    }

    func testRingBufferRetainedHistoryAndRewindAcrossWrapAround() {
        let ring = RingBuffer(capacity: 16, maxRetainedHistory: 8)
        let first = Data(0..<12)
        XCTAssertEqual(ring.write(first), 12)
        XCTAssertEqual(ring.readData(count: 10), Data(0..<10))
        XCTAssertEqual(ring.historyBytes, 8)
        XCTAssertEqual(ring.availableBytes, 2)
        XCTAssertEqual(ring.freeSpace, 6)

        // Write 6 more bytes forcing wrap-around while protecting the 8 retained history bytes (2..<10).
        let second = Data(12..<18)
        XCTAssertEqual(ring.write(second), 6)
        XCTAssertTrue(ring.isFull)
        XCTAssertEqual(ring.historyBytes, 8)
        XCTAssertEqual(ring.availableBytes, 8)

        // Rewind full retained history and read back exact contiguous byte sequence (2..<18).
        XCTAssertEqual(ring.rewind(count: 8), 8)
        XCTAssertEqual(ring.historyBytes, 0)
        XCTAssertEqual(ring.availableBytes, 16)
        XCTAssertEqual(ring.readData(count: 16), Data(2..<18))
        XCTAssertEqual(ring.historyBytes, 8)

        ring.reset()
        XCTAssertEqual(ring.historyBytes, 0)
        XCTAssertEqual(ring.freeSpace, 16)
    }

    // MARK: - OfflineCacheManager Tests

    func testOfflineCacheLocalFirstLookupAndLRUEviction() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = OfflineCacheManager(cacheDirectory: tempDir, maxCacheSizeBytes: 100)
        let serverID = UUID()

        let trackA = Track(serverID: serverID, title: "A", artistName: "Artist", filePath: "/music/a.flac", fileSize: 50)
        let trackB = Track(serverID: serverID, title: "B", artistName: "Artist", filePath: "/music/b.flac", fileSize: 50)
        let trackC = Track(serverID: serverID, title: "C", artistName: "Artist", filePath: "/music/c.flac", fileSize: 50)

        try await cache.storeData(Data(repeating: 0xAA, count: 50), for: trackA)
        try await Task.sleep(for: .milliseconds(20))
        try await cache.storeData(Data(repeating: 0xBB, count: 50), for: trackB)
        try await Task.sleep(for: .milliseconds(20))

        // Touch trackA so trackB becomes the least recently used.
        let urlA = await cache.cachedFileURL(for: trackA)
        XCTAssertNotNil(urlA)
        try await Task.sleep(for: .milliseconds(20))

        // Storing trackC (50 bytes) exceeds 100-byte limit -> trackB should be evicted.
        try await cache.storeData(Data(repeating: 0xCC, count: 50), for: trackC)

        let totalSize = await cache.totalCacheSizeBytes()
        XCTAssertEqual(totalSize, 100)
        let isACached = await cache.isCached(trackA)
        let isBCached = await cache.isCached(trackB)
        let isCCached = await cache.isCached(trackC)
        XCTAssertTrue(isACached)
        XCTAssertFalse(isBCached)
        XCTAssertTrue(isCCached)
    }

    // MARK: - BufferedRemoteInputSource Tests

    func testBufferedRemoteInputSourceUsesOfflineCacheWithoutNetworkIO() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BufferedLocalTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = OfflineCacheManager(cacheDirectory: tempDir, maxCacheSizeBytes: 1024 * 1024)
        let payload = Data((0..<256).map { UInt8($0 % 251) })
        let track = Track(
            serverID: UUID(),
            title: "Cached Track",
            artistName: "Artist",
            filePath: "/music/cached.flac",
            fileSize: Int64(payload.count)
        )
        try await cache.storeData(payload, for: track)

        let mockProvider = MockRemoteMediaProvider(payload: Data())
        let source = BufferedRemoteInputSource(
            track: track,
            provider: mockProvider,
            offlineCacheManager: cache
        )

        try await source.open()
        XCTAssertTrue(source.isUsingLocalCache)
        XCTAssertEqual(source.totalLength, Int64(payload.count))

        let firstHalf = try await source.readAsync(count: 100)
        XCTAssertEqual(firstHalf, payload.subdata(in: 0..<100))

        try await source.seek(toOffset: 200)
        let tail = try await source.readAsync(count: 56)
        XCTAssertEqual(tail, payload.subdata(in: 200..<256))

        let networkCalls = mockProvider.readRangeCallCount
        XCTAssertEqual(networkCalls, 0, "Offline cached playback must not perform network I/O")
        source.close()
    }

    func testBufferedRemoteInputSourceSeekCancelsStalePrefetchAndReadsFromTargetOffset() async throws {
        let payload = Data((0..<(512 * 1024)).map { UInt8($0 % 255) })
        let track = Track(
            serverID: UUID(),
            title: "Remote Track",
            artistName: "Artist",
            filePath: "/music/remote.flac",
            fileSize: Int64(payload.count)
        )

        let mockProvider = MockRemoteMediaProvider(
            payload: payload,
            perReadDelay: .milliseconds(30)
        )
        let config = BufferedRemoteInputSource.Configuration(
            windowSize: 128 * 1024,
            chunkSize: 32 * 1024,
            lowWaterMark: 32 * 1024,
            writeThroughToOfflineCache: false
        )
        let source = BufferedRemoteInputSource(
            track: track,
            provider: mockProvider,
            configuration: config
        )

        try await source.open()
        XCTAssertFalse(source.isUsingLocalCache)

        // Read initial bytes, then jump far ahead to trigger seek cancellation of stale prefetch.
        let head = try await source.readAsync(count: 1024)
        XCTAssertEqual(head, payload.subdata(in: 0..<1024))

        let targetOffset: Int64 = 384 * 1024
        try await source.seek(toOffset: targetOffset)

        let seekedData = try await source.readAsync(count: 4096)
        XCTAssertEqual(
            seekedData,
            payload.subdata(in: Int(targetOffset)..<Int(targetOffset + 4096))
        )
        XCTAssertGreaterThan(mockProvider.cancelledRequestCount, 0)
        XCTAssertTrue(mockProvider.requestedOffsets.contains(targetOffset))
        source.close()
    }

    func testBufferedRemoteInputSourceOverlappingMP3ReadsAvoidHTTPStorm() async throws {
        // Reproduces the exact MP3 diagnostic log pattern: 65,536-byte sliding reads marching forward
        // by +8,359 bytes (~8 MP3 frames at 320 kbps). Without retained history / in-buffer rewind,
        // every single read triggers a backward seek, cancels prefetch, and issues a new HTTP Range GET.
        let totalSize = 2 * 1024 * 1024
        let payload = Data((0..<totalSize).map { UInt8(($0 &* 31 &+ 7) & 0xFF) })
        let track = Track(
            serverID: UUID(),
            title: "MP3 Stream",
            artistName: "Artist",
            filePath: "/music/stream.mp3",
            fileSize: Int64(totalSize),
            audioFormat: "MP3"
        )

        let mockProvider = MockRemoteMediaProvider(payload: payload)
        let config = BufferedRemoteInputSource.Configuration(
            windowSize: 1 * 1024 * 1024,
            chunkSize: 128 * 1024,
            lowWaterMark: 512 * 1024,
            backwardHistorySize: 256 * 1024,
            writeThroughToOfflineCache: false
        )
        let source = BufferedRemoteInputSource(
            track: track,
            provider: mockProvider,
            configuration: config
        )

        try await source.open()
        let startAudioOffset: Int64 = 119_463
        let readWindowSize = 65_536
        let forwardStride: Int64 = 8_359
        let iterations = 40

        // Jump to MP3 frame 0 (past ID3v2 tag), then measure request count across 40 overlapping reads.
        try await source.seek(toOffset: startAudioOffset)
        let initialData = try await source.readAsync(count: readWindowSize)
        XCTAssertEqual(
            initialData,
            payload.subdata(in: Int(startAudioOffset)..<Int(startAudioOffset + Int64(readWindowSize)))
        )

        let requestsBeforeLoop = mockProvider.readRangeCallCount
        let cancelsBeforeLoop = mockProvider.cancelledRequestCount

        for i in 1...iterations {
            let offset = startAudioOffset + Int64(i) * forwardStride
            try await source.seek(toOffset: offset)

            var collected = Data(capacity: readWindowSize)
            while collected.count < readWindowSize {
                let chunk = try await source.readAsync(count: readWindowSize - collected.count)
                XCTAssertFalse(chunk.isEmpty, "Unexpected EOF at offset \(offset)")
                collected.append(chunk)
            }
            let expected = payload.subdata(in: Int(offset)..<Int(offset + Int64(readWindowSize)))
            XCTAssertEqual(collected, expected, "Byte mismatch on iteration \(i) at offset \(offset)")
        }

        let loopRequests = mockProvider.readRangeCallCount - requestsBeforeLoop
        let loopCancels = mockProvider.cancelledRequestCount - cancelsBeforeLoop

        // 40 reads * 8,359 bytes + 65,536 bytes ≈ 400 KB; at 128 KB chunks this should only need a handful
        // of sequential range fetches (never 40+ per-read HTTP requests!).
        XCTAssertLessThanOrEqual(loopRequests, 12, "Detected HTTP range storm: \(loopRequests) requests for \(iterations) overlapping MP3 reads")
        XCTAssertEqual(loopCancels, 0, "Overlapping MP3 sliding reads must not cancel active prefetch")
        source.close()
    }

    func testBufferedRemoteInputSourceForwardSeekAndBackwardBeyondHistory() async throws {
        let totalSize = 512 * 1024
        let payload = Data((0..<totalSize).map { UInt8($0 % 251) })
        let track = Track(
            serverID: UUID(),
            title: "Seek Test",
            artistName: "Artist",
            filePath: "/music/seek.mp3",
            fileSize: Int64(totalSize),
            audioFormat: "MP3"
        )

        let mockProvider = MockRemoteMediaProvider(payload: payload)
        let config = BufferedRemoteInputSource.Configuration(
            windowSize: 256 * 1024,
            chunkSize: 64 * 1024,
            lowWaterMark: 64 * 1024,
            backwardHistorySize: 64 * 1024,
            writeThroughToOfflineCache: false
        )
        let source = BufferedRemoteInputSource(
            track: track,
            provider: mockProvider,
            configuration: config
        )

        try await source.open()
        let first = try await source.readAsync(count: 16 * 1024)
        XCTAssertEqual(first, payload.subdata(in: 0..<(16 * 1024)))

        // Wait briefly so prefetch fills ahead, then test exact-edge forward skip & beyond-history backward seek.
        try await Task.sleep(for: .milliseconds(30))
        let cancelsBeforeForward = mockProvider.cancelledRequestCount
        let available = source.bufferedBytes
        let edgeOffset = source.currentOffset + Int64(available)
        if available > 0 && edgeOffset + 1024 <= Int64(totalSize) {
            try await source.seek(toOffset: edgeOffset)
            XCTAssertEqual(mockProvider.cancelledRequestCount, cancelsBeforeForward, "Exact-boundary forward seek should not cancel prefetch")
            let edgeData = try await source.readAsync(count: 1024)
            XCTAssertEqual(edgeData, payload.subdata(in: Int(edgeOffset)..<Int(edgeOffset + 1024)))
        }

        // Move far forward past the 64 KB history limit, then seek back to 0 and verify exact bytes.
        try await source.seek(toOffset: 256 * 1024)
        let mid = try await source.readAsync(count: 1024)
        XCTAssertEqual(mid, payload.subdata(in: (256 * 1024)..<(256 * 1024 + 1024)))

        try await source.seek(toOffset: 0)
        let backAtStart = try await source.readAsync(count: 2048)
        XCTAssertEqual(backAtStart, payload.subdata(in: 0..<2048))
        source.close()
    }
}

// MARK: - Test Double

private final class MockRemoteMediaProvider: RemoteMediaProvider, @unchecked Sendable {
    struct State {
        var readRangeCallCount: Int = 0
        var cancelledRequestCount: Int = 0
        var requestedOffsets: [Int64] = []
    }

    let profile: ServerProfile
    private let payload: Data
    private let perReadDelay: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(payload: Data, perReadDelay: Duration = .zero) {
        self.profile = ServerProfile(
            name: "Mock NAS",
            protocolType: .webdav,
            primaryHost: "192.168.1.10"
        )
        self.payload = payload
        self.perReadDelay = perReadDelay
    }

    var readRangeCallCount: Int {
        state.withLock { $0.readRangeCallCount }
    }

    var cancelledRequestCount: Int {
        state.withLock { $0.cancelledRequestCount }
    }

    var requestedOffsets: [Int64] {
        state.withLock { $0.requestedOffsets }
    }

    func testConnection() async throws -> ServerCapabilities {
        ServerCapabilities(supportsRangeRequests: true)
    }

    func listDirectory(path: String) async throws -> [RemoteFileEntry] {
        []
    }

    func stat(path: String) async throws -> RemoteFileEntry {
        RemoteFileEntry(
            name: URL(fileURLWithPath: path).lastPathComponent,
            path: path,
            isDirectory: false,
            size: Int64(payload.count)
        )
    }

    func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        state.withLock {
            $0.readRangeCallCount += 1
            $0.requestedOffsets.append(offset)
        }

        if perReadDelay > .zero {
            do {
                try await Task.sleep(for: perReadDelay)
            } catch {
                state.withLock { $0.cancelledRequestCount += 1 }
                throw error
            }
        }

        guard let clamped = try RemotePathUtilities.clampByteRange(
            offset: offset,
            length: length,
            totalSize: Int64(payload.count)
        ) else {
            return Data()
        }

        return payload.subdata(in: Int(clamped.start)..<Int(clamped.end + 1))
    }

    func openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

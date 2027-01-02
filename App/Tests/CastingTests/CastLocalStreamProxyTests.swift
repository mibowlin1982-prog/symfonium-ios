import XCTest
@testable import Casting
@testable import Core

final class CastLocalStreamProxyTests: XCTestCase {
    // MARK: - HTTP Request & Route Parsing

    func testParseStreamRequestAndHeaders() {
        let token = UUID().uuidString
        let trackID = UUID()
        let raw = """
        GET /stream/\(token)/\(trackID.uuidString).flac HTTP/1.1\r
        Host: 192.168.1.50:54321\r
        Range: bytes=1024-4095\r
        User-Agent: Chromecast\r
        \r
        """
        let request = CastHTTPRequestParser.parse(Data(raw.utf8))
        XCTAssertNotNil(request)
        XCTAssertEqual(request?.method, .get)
        XCTAssertEqual(request?.headerValue(for: "Range"), "bytes=1024-4095")
        XCTAssertEqual(
            request?.route,
            .stream(token: token, trackID: trackID, fileExtension: "flac")
        )
    }

    func testParseHeadArtworkRequest() {
        let token = UUID().uuidString
        let hash = "abcdef123456"
        let raw = "HEAD /artwork/\(token)/\(hash).jpg HTTP/1.1\r\nHost: 192.168.1.50:54321\r\n\r\n"
        let request = CastHTTPRequestParser.parse(Data(raw.utf8))
        XCTAssertEqual(request?.method, .head)
        XCTAssertEqual(request?.route, .artwork(token: token, albumHash: hash))
    }

    // MARK: - Range Header Parsing

    func testRangeParserClosedOpenAndSuffixRanges() {
        // Closed range
        let closed = CastByteRangeParser.parse(headerValue: "bytes=0-1023", totalLength: 10_000)
        XCTAssertEqual(
            closed,
            .partial(CastByteRange(start: 0, end: 1023, totalLength: 10_000))
        )

        // Open-ended range
        let open = CastByteRangeParser.parse(headerValue: "bytes=5000-", totalLength: 10_000)
        XCTAssertEqual(
            open,
            .partial(CastByteRange(start: 5000, end: 9999, totalLength: 10_000))
        )

        // Suffix range
        let suffix = CastByteRangeParser.parse(headerValue: "bytes=-512", totalLength: 10_000)
        XCTAssertEqual(
            suffix,
            .partial(CastByteRange(start: 9488, end: 9999, totalLength: 10_000))
        )

        // Clamped end beyond totalLength
        let clamped = CastByteRangeParser.parse(headerValue: "bytes=9000-99999", totalLength: 10_000)
        XCTAssertEqual(
            clamped,
            .partial(CastByteRange(start: 9000, end: 9999, totalLength: 10_000))
        )

        // Missing Range -> full
        let full = CastByteRangeParser.parse(headerValue: nil, totalLength: 10_000)
        XCTAssertEqual(full, .full(totalLength: 10_000))

        // Out-of-bounds -> unsatisfiable
        let invalid = CastByteRangeParser.parse(headerValue: "bytes=10000-10500", totalLength: 10_000)
        XCTAssertEqual(invalid, .unsatisfiable(totalLength: 10_000))
    }

    // MARK: - 206 vs 200 Status Code & Content-Range Formatting

    func testBuildStreamResponse200And206And416() {
        let fullResult = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: nil,
            totalLength: 4096,
            mimeType: "audio/flac"
        )
        XCTAssertEqual(fullResult.header.statusCode, 200)
        XCTAssertEqual(fullResult.header.headerValue(for: "Content-Length"), "4096")
        XCTAssertEqual(fullResult.header.headerValue(for: "Accept-Ranges"), "bytes")
        XCTAssertEqual(fullResult.header.headerValue(for: "Content-Type"), "audio/flac")
        XCTAssertNil(fullResult.header.headerValue(for: "Content-Range"))

        let partialResult = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: "bytes=100-599",
            totalLength: 4096,
            mimeType: "audio/flac"
        )
        XCTAssertEqual(partialResult.header.statusCode, 206)
        XCTAssertEqual(partialResult.header.reasonPhrase, "Partial Content")
        XCTAssertEqual(partialResult.header.headerValue(for: "Content-Length"), "500")
        XCTAssertEqual(partialResult.header.headerValue(for: "Content-Range"), "bytes 100-599/4096")
        XCTAssertEqual(partialResult.byteRange?.contentRangeHeader, "bytes 100-599/4096")

        let headPartial = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .head,
            rangeHeader: "bytes=0-0",
            totalLength: 4096,
            mimeType: "audio/mp4"
        )
        XCTAssertEqual(headPartial.header.statusCode, 206)
        XCTAssertEqual(headPartial.header.headerValue(for: "Content-Length"), "1")
        XCTAssertEqual(headPartial.header.headerValue(for: "Content-Range"), "bytes 0-0/4096")

        let unsatisfiable = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: "bytes=5000-6000",
            totalLength: 4096,
            mimeType: "audio/flac"
        )
        XCTAssertEqual(unsatisfiable.header.statusCode, 416)
        XCTAssertEqual(unsatisfiable.header.headerValue(for: "Content-Range"), "bytes */4096")
    }

    // MARK: - Token Validation & 403 Rejection

    func testInvalidTokenRejectedWith403() {
        let sessionToken = UUID().uuidString
        XCTAssertTrue(CastLocalStreamProxy.validateToken(sessionToken, expectedToken: sessionToken))
        XCTAssertFalse(CastLocalStreamProxy.validateToken("wrong-token", expectedToken: sessionToken))
        XCTAssertFalse(CastLocalStreamProxy.validateToken(nil, expectedToken: sessionToken))
        XCTAssertFalse(CastLocalStreamProxy.validateToken("", expectedToken: sessionToken))
        XCTAssertFalse(CastLocalStreamProxy.validateToken(sessionToken, expectedToken: nil))

        let forbidden = CastLocalStreamProxy.buildForbiddenResponseHeader()
        XCTAssertEqual(forbidden.statusCode, 403)
        XCTAssertEqual(forbidden.reasonPhrase, "Forbidden")
        let serialized = String(decoding: forbidden.serialized(), as: UTF8.self)
        XCTAssertTrue(serialized.hasPrefix("HTTP/1.1 403 Forbidden\r\n"))
    }

    // MARK: - MIME Type Mapping

    func testMimeTypeMapping() {
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "flac"), "audio/flac")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: ".FLAC"), "audio/flac")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "m4a"), "audio/mp4")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "m4b"), "audio/mp4")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "mp4"), "audio/mp4")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "alac"), "audio/mp4")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "mp3"), "audio/mpeg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "wav"), "audio/wav")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "ogg"), "audio/ogg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "opus"), "audio/ogg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "webm"), "audio/webm")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "weba"), "audio/webm")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "aiff"), "audio/aiff")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "aif"), "audio/aiff")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "jpg"), "image/jpeg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "unknown"), "application/octet-stream")
    }

    // MARK: - Listener Health & Multi-Range Stream Helpers

    func testListenerHealthStatusDetectsFailedCancelledAndNonReady() {
        XCTAssertEqual(
            CastLocalStreamProxy.listenerHealthStatus(
                hasListener: true,
                hasEndpoint: true,
                isReady: true,
                isFailed: false,
                isCancelled: false
            ),
            .healthy
        )
        XCTAssertEqual(
            CastLocalStreamProxy.listenerHealthStatus(
                hasListener: true,
                hasEndpoint: true,
                isReady: false,
                isFailed: true,
                isCancelled: false
            ),
            .restartRequired(reason: "listener failed")
        )
        XCTAssertEqual(
            CastLocalStreamProxy.listenerHealthStatus(
                hasListener: true,
                hasEndpoint: true,
                isReady: false,
                isFailed: false,
                isCancelled: true
            ),
            .restartRequired(reason: "listener cancelled")
        )
        XCTAssertEqual(
            CastLocalStreamProxy.listenerHealthStatus(
                hasListener: true,
                hasEndpoint: true,
                isReady: false,
                isFailed: false,
                isCancelled: false
            ),
            .restartRequired(reason: "listener not ready")
        )
        XCTAssertEqual(
            CastLocalStreamProxy.listenerHealthStatus(
                hasListener: false,
                hasEndpoint: true,
                isReady: true,
                isFailed: false,
                isCancelled: false
            ),
            .restartRequired(reason: "not running")
        )
    }

    func testBackToBackRangeClampingAndTransferSummary() {
        let totalLength: Int64 = 12_451_840
        let initial = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: "bytes=0-",
            totalLength: totalLength,
            mimeType: "audio/mp4"
        )
        XCTAssertEqual(initial.header.statusCode, 206)
        XCTAssertEqual(initial.header.headerValue(for: "Content-Range"), "bytes 0-12451839/12451840")
        XCTAssertEqual(initial.header.headerValue(for: "Content-Length"), "12451840")
        XCTAssertEqual(initial.header.headerValue(for: "Access-Control-Allow-Origin"), "*")

        let seek = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: "bytes=6225920-",
            totalLength: totalLength,
            mimeType: "audio/mp4"
        )
        XCTAssertEqual(seek.header.statusCode, 206)
        XCTAssertEqual(seek.header.headerValue(for: "Content-Range"), "bytes 6225920-12451839/12451840")
        XCTAssertEqual(seek.header.headerValue(for: "Content-Length"), "6225920")

        let range = seek.byteRange!
        XCTAssertEqual(range.clampedChunkLength(offset: 6_225_920, maxChunkSize: 256 * 1024), 256 * 1024)
        XCTAssertEqual(range.clampedChunkLength(offset: 12_451_800, maxChunkSize: 256 * 1024), 40)
        XCTAssertEqual(range.clampedChunkLength(offset: 12_451_840, maxChunkSize: 256 * 1024), 0)

        let complete = CastStreamTransferSummary(requestedCount: 6_225_920, bytesSent: 6_225_920, terminationReason: "completed")
        XCTAssertTrue(complete.isComplete)
        let early = CastStreamTransferSummary(requestedCount: 6_225_920, bytesSent: 262_144, terminationReason: "emptyRead")
        XCTAssertFalse(early.isComplete)
    }

    // MARK: - CORS & Zero-Length Range Safety

    func testStreamResponseIncludesCORSAndZeroLengthNilRange() {
        let ok = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: nil,
            totalLength: 1024,
            mimeType: "audio/mp4"
        )
        XCTAssertEqual(ok.header.headerValue(for: "Access-Control-Allow-Origin"), "*")

        let partial = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: "bytes=0-99",
            totalLength: 1024,
            mimeType: "audio/mp4"
        )
        XCTAssertEqual(partial.header.headerValue(for: "Access-Control-Allow-Origin"), "*")

        let empty = CastLocalStreamProxy.buildStreamResponseHeader(
            method: .get,
            rangeHeader: nil,
            totalLength: 0,
            mimeType: "audio/flac"
        )
        XCTAssertEqual(empty.header.statusCode, 200)
        XCTAssertEqual(empty.header.headerValue(for: "Content-Length"), "0")
        XCTAssertNil(empty.byteRange)
    }

    // MARK: - LAN Interface Selection

    func testLANInterfaceSelectionPrefersEn0PrivateOverLinkLocalVPNAndCellular() {
        let candidates = [
            CastNetworkInterfaceCandidate(name: "lo0", ipv4: "127.0.0.1", isUp: true, isRunning: true, isLoopback: true),
            CastNetworkInterfaceCandidate(name: "pdp_ip0", ipv4: "100.64.12.3", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "utun3", ipv4: "10.8.0.2", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "en0", ipv4: "169.254.10.20", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "en0", ipv4: "192.168.50.12", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "en2", ipv4: "192.168.1.99", isUp: true, isRunning: true, isLoopback: false)
        ]
        let selected = CastLocalStreamProxy.selectBestLANInterface(from: candidates)
        XCTAssertEqual(selected?.name, "en0")
        XCTAssertEqual(selected?.ipv4, "192.168.50.12")
    }

    func testLANInterfaceSelectionFallsBackToOtherEnAndRejectsDownOrLinkLocal() {
        let fallbackCandidates = [
            CastNetworkInterfaceCandidate(name: "en0", ipv4: "192.168.1.10", isUp: true, isRunning: false, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "en0", ipv4: "169.254.1.2", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "utun1", ipv4: "10.0.0.2", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "en2", ipv4: "172.16.4.8", isUp: true, isRunning: true, isLoopback: false)
        ]
        let fallback = CastLocalStreamProxy.selectBestLANInterface(from: fallbackCandidates)
        XCTAssertEqual(fallback?.name, "en2")
        XCTAssertEqual(fallback?.ipv4, "172.16.4.8")

        let onlyBadCandidates = [
            CastNetworkInterfaceCandidate(name: "lo0", ipv4: "127.0.0.1", isUp: true, isRunning: true, isLoopback: true),
            CastNetworkInterfaceCandidate(name: "pdp_ip0", ipv4: "10.1.2.3", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "awdl0", ipv4: "169.254.5.6", isUp: true, isRunning: true, isLoopback: false),
            CastNetworkInterfaceCandidate(name: "en0", ipv4: "0.0.0.0", isUp: true, isRunning: true, isLoopback: false)
        ]
        XCTAssertNil(CastLocalStreamProxy.selectBestLANInterface(from: onlyBadCandidates))

        XCTAssertTrue(CastLocalStreamProxy.isPrivateLANIPv4("192.168.1.1"))
        XCTAssertTrue(CastLocalStreamProxy.isPrivateLANIPv4("10.0.0.5"))
        XCTAssertTrue(CastLocalStreamProxy.isPrivateLANIPv4("172.16.0.1"))
        XCTAssertTrue(CastLocalStreamProxy.isPrivateLANIPv4("172.31.255.254"))
        XCTAssertFalse(CastLocalStreamProxy.isPrivateLANIPv4("172.32.0.1"))
        XCTAssertFalse(CastLocalStreamProxy.isPrivateLANIPv4("169.254.1.1"))
        XCTAssertFalse(CastLocalStreamProxy.isRoutableLANIPv4("169.254.1.1"))
        XCTAssertFalse(CastLocalStreamProxy.isRoutableLANIPv4("127.0.0.1"))
        XCTAssertFalse(CastLocalStreamProxy.isRoutableLANIPv4("0.0.0.0"))
        XCTAssertFalse(CastLocalStreamProxy.isRoutableLANIPv4("224.0.0.1"))
        XCTAssertTrue(CastLocalStreamProxy.isRoutableLANIPv4("192.168.50.12"))
    }

    // MARK: - Cast Queue Windowing

    func testQueueWindowBoundsLargeQueuesAroundCurrentIndex() {
        XCTAssertEqual(CastQueueSync.queueWindow(totalCount: 0, currentIndex: nil, maxItems: 50), 0..<0)
        XCTAssertEqual(CastQueueSync.queueWindow(totalCount: 14, currentIndex: 3, maxItems: 50), 0..<14)
        XCTAssertEqual(CastQueueSync.queueWindow(totalCount: 200, currentIndex: 0, maxItems: 50), 0..<50)
        XCTAssertEqual(CastQueueSync.queueWindow(totalCount: 200, currentIndex: 100, maxItems: 50), 90..<140)
        XCTAssertEqual(CastQueueSync.queueWindow(totalCount: 200, currentIndex: 199, maxItems: 50), 150..<200)
        XCTAssertEqual(CastQueueSync.queueWindow(totalCount: 200, currentIndex: nil, maxItems: 50), 0..<50)
    }
}

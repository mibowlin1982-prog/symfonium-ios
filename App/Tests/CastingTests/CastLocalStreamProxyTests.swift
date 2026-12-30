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
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "mp4"), "audio/mp4")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "alac"), "audio/mp4")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "mp3"), "audio/mpeg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "wav"), "audio/wav")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "ogg"), "audio/ogg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "opus"), "audio/ogg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "jpg"), "image/jpeg")
        XCTAssertEqual(CastLocalStreamProxy.mimeType(forExtension: "unknown"), "application/octet-stream")
    }
}

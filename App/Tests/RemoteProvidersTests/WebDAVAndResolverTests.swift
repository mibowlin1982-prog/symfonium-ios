import Core
import Foundation
import XCTest
@testable import RemoteProviders

final class WebDAVAndResolverTests: XCTestCase {

    // MARK: - UTF-8 CJK Path Encoding / Decoding

    func testUTF8CJKPathEncodingAndDecoding() {
        let cjkPath = "/music/周杰倫/稻香 (Live) + 夜に駆ける.flac"
        let encoded = RemotePathUtilities.percentEncodePath(cjkPath)
        XCTAssertTrue(encoded.contains("%E5%91%A8%E6%9D%B0%E5%80%AB"))
        XCTAssertTrue(encoded.contains("%E5%A4%9C%E3%81%AB%E9%A7%86%E3%81%91%E3%82%8B"))

        let decoded = RemotePathUtilities.percentDecodePath(encoded)
        XCTAssertEqual(decoded, cjkPath)
        XCTAssertTrue(decoded.contains("+"))
    }

    func testSynologyIgnoredPatterns() {
        let patterns = ServerProfile.defaultSynologyIgnoredPatterns
        XCTAssertTrue(RemotePathUtilities.isIgnored(name: "@eaDir", patterns: patterns))
        XCTAssertTrue(RemotePathUtilities.isIgnored(name: "#recycle", patterns: patterns))
        XCTAssertTrue(RemotePathUtilities.isIgnored(name: "@SynoResource", patterns: patterns))
        XCTAssertTrue(RemotePathUtilities.isIgnored(name: ".DS_Store", patterns: patterns))
        XCTAssertTrue(RemotePathUtilities.isIgnored(name: "._01_Track.flac", patterns: patterns))
        XCTAssertFalse(RemotePathUtilities.isIgnored(name: "01_稻香.flac", patterns: patterns))
    }

    // MARK: - WebDAV Multistatus XML Parsing

    func testPropfindPrefixedDAVNamespaceAndCJKHref() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/music/%E5%91%A8%E6%9D%B0%E5%80%AB/</D:href>
            <D:propstat>
              <D:prop>
                <D:resourcetype><D:collection/></D:resourcetype>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
          <D:response>
            <D:href>/music/%E5%91%A8%E6%9D%B0%E5%80%AB/%E7%A8%BB%E9%A6%99.flac</D:href>
            <D:propstat>
              <D:prop>
                <D:displayname>稻香.flac</D:displayname>
                <D:getcontentlength>34567890</D:getcontentlength>
                <D:getlastmodified>Mon, 15 Jan 2024 10:30:00 GMT</D:getlastmodified>
                <D:getcontenttype>audio/flac</D:getcontenttype>
                <D:getetag>"abc-123"</D:getetag>
                <D:resourcetype/>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """

        let parser = PropfindXMLParser()
        let entries = try parser.parse(
            data: Data(xml.utf8),
            requestPath: "/music/周杰倫",
            excludeRequestPath: true
        )

        XCTAssertEqual(entries.count, 1)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.name, "稻香.flac")
        XCTAssertEqual(entry.path, "/music/周杰倫/稻香.flac")
        XCTAssertFalse(entry.isDirectory)
        XCTAssertEqual(entry.size, 34_567_890)
        XCTAssertEqual(entry.contentType, "audio/flac")
        XCTAssertEqual(entry.etag, "abc-123")
        XCTAssertNotNil(entry.modifiedAt)
    }

    func testPropfindUnprefixedDAVNamespace() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <multistatus xmlns="DAV:">
          <response>
            <href>/music/</href>
            <propstat>
              <prop>
                <resourcetype><collection/></resourcetype>
              </prop>
              <status>HTTP/1.1 200 OK</status>
            </propstat>
          </response>
          <response>
            <href>/music/YOASOBI/</href>
            <propstat>
              <prop>
                <resourcetype><collection/></resourcetype>
              </prop>
              <status>HTTP/1.1 200 OK</status>
            </propstat>
          </response>
          <response>
            <href>/music/%E5%A4%9C%E3%81%AB%E9%A7%86%E3%81%91%E3%82%8B.flac</href>
            <propstat>
              <prop>
                <getcontentlength>123456</getcontentlength>
                <resourcetype/>
              </prop>
              <status>HTTP/1.1 200 OK</status>
            </propstat>
          </response>
        </multistatus>
        """

        let parser = PropfindXMLParser()
        let entries = try parser.parse(
            data: Data(xml.utf8),
            requestPath: "/music",
            excludeRequestPath: true
        )

        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries[0].isDirectory)
        XCTAssertEqual(entries[0].name, "YOASOBI")
        XCTAssertEqual(entries[0].path, "/music/YOASOBI")

        XCTAssertFalse(entries[1].isDirectory)
        XCTAssertEqual(entries[1].name, "夜に駆ける.flac")
        XCTAssertEqual(entries[1].size, 123_456)
    }

    // MARK: - EndpointResolver LAN -> DDNS Fallback & QuickConnect Rejection

    func testEndpointResolverPrefersPrimaryLAN() async throws {
        let profile = ServerProfile.synologyDS223Preset(
            protocolType: .webdav,
            primaryLANHost: "192.168.1.50",
            fallbackDDNSHost: "ds223.synology.me"
        )

        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.2,
            retryBackoffSeconds: 0.0,
            tcpProbe: { host, _, _ in
                host == "192.168.1.50"
            }
        )

        let resolved = try await resolver.resolve(profile: profile)
        XCTAssertEqual(resolved.host, "192.168.1.50")
        XCTAssertEqual(resolved.port, 5006)
        XCTAssertFalse(resolved.usedFallback)
    }

    func testEndpointResolverFallsBackToDDNSWhenPrimaryUnreachable() async throws {
        let profile = ServerProfile.synologyDS223Preset(
            protocolType: .webdav,
            primaryLANHost: "192.168.1.50",
            fallbackDDNSHost: "ds223.synology.me"
        )

        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.2,
            retryBackoffSeconds: 0.0,
            tcpProbe: { host, _, _ in
                host == "ds223.synology.me"
            }
        )

        let resolved = try await resolver.resolve(profile: profile)
        XCTAssertEqual(resolved.host, "ds223.synology.me")
        XCTAssertEqual(resolved.port, 5006)
        XCTAssertTrue(resolved.usedFallback)
    }

    func testEndpointResolverRejectsQuickConnect() async {
        let profile = ServerProfile(
            name: "QuickConnect",
            protocolType: .webdav,
            primaryHost: "myid.quickconnect.to"
        )
        let resolver = EndpointResolver(tcpProbe: { _, _, _ in true })

        do {
            _ = try await resolver.resolve(profile: profile)
            XCTFail("Expected QuickConnect host to be rejected")
        } catch let error as RemoteProviderError {
            XCTAssertEqual(error, .quickConnectUnsupported)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testEndpointResolverEmitsWakingNASOnSpinUpRetry() async throws {
        let recorder = StateRecorder()
        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.1,
            retryBackoffSeconds: 0.0,
            sleepHandler: { _ in }
        )

        let attemptCounter = AttemptCounter()
        let value = try await resolver.executeWithSpinUpRetry(
            timeoutSeconds: 10.0,
            onStateChange: { state in
                recorder.append(state)
            }
        ) { timeout in
            XCTAssertGreaterThanOrEqual(timeout, 15.0)
            let attempt = attemptCounter.increment()
            if attempt == 1 {
                throw RemoteProviderError.timeout
            }
            return "awake"
        }

        XCTAssertEqual(value, "awake")
        XCTAssertTrue(recorder.states.contains(.wakingNAS(attempt: 1)))
    }

    // MARK: - Byte Range Boundary Clamping & HTTP 206 Verification

    func testClampByteRangeBoundaries() throws {
        let normal = try RemotePathUtilities.clampByteRange(offset: 10, length: 20, totalSize: 100)
        XCTAssertEqual(normal?.start, 10)
        XCTAssertEqual(normal?.end, 29)

        let clampedEOF = try RemotePathUtilities.clampByteRange(offset: 90, length: 50, totalSize: 100)
        XCTAssertEqual(clampedEOF?.start, 90)
        XCTAssertEqual(clampedEOF?.end, 99)

        let pastEOF = try RemotePathUtilities.clampByteRange(offset: 100, length: 10, totalSize: 100)
        XCTAssertNil(pastEOF)

        let zeroLength = try RemotePathUtilities.clampByteRange(offset: 0, length: 0, totalSize: 100)
        XCTAssertNil(zeroLength)

        XCTAssertThrowsError(try RemotePathUtilities.clampByteRange(offset: -1, length: 10, totalSize: 100))
        XCTAssertThrowsError(try RemotePathUtilities.clampByteRange(offset: 0, length: -5, totalSize: 100))
    }

    func testWebDAVReadRangeVerifies206PartialContent() async throws {
        let profile = ServerProfile.synologyDS223Preset(
            protocolType: .webdav,
            primaryLANHost: "127.0.0.1",
            useTLS: false,
            pinSelfSignedTLS: false
        )
        let resolver = EndpointResolver(tcpProbe: { _, _, _ in true })

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockWebDAVURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        MockWebDAVURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-3")
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": "bytes 0-3/10"]
            )!
            return (response, Data([0x66, 0x4C, 0x61, 0x43]))
        }

        let provider = WebDAVProvider(
            profile: profile,
            endpointResolver: resolver,
            urlSession: mockSession
        )

        let data = try await provider.readRange(path: "/music/test.flac", offset: 0, length: 4)
        XCTAssertEqual(data, Data([0x66, 0x4C, 0x61, 0x43]))

        MockWebDAVURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (response, Data([0x01, 0x02]))
        }

        do {
            _ = try await provider.readRange(path: "/music/test.flac", offset: 0, length: 4)
            XCTFail("Expected 200 OK to fail 206 Partial Content verification")
        } catch let error as RemoteProviderError {
            XCTAssertEqual(error, .rangeNotSupported)
        }
    }

    func testPropfindAbsoluteURLWithUnencodedCJK() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>https://111.185.72.10:5006/music/周杰倫/稻香.flac</D:href>
            <D:propstat>
              <D:prop>
                <D:getcontentlength>1234567</D:getcontentlength>
                <D:resourcetype/>
              </D:prop>
              <D:status>HTTP/1.1 200 OK</D:status>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """
        let entries = try PropfindXMLParser().parse(
            data: Data(xml.utf8),
            requestPath: "/music/周杰倫",
            excludeRequestPath: true
        )
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.path, "/music/周杰倫/稻香.flac")
        XCTAssertEqual(entries.first?.name, "稻香.flac")
    }

    func testWebDAVSendsBasicAuthFromStaticCredentialStore() async throws {
        let profile = ServerProfile(
            name: "Auth Test",
            protocolType: .webdav,
            primaryHost: "127.0.0.1",
            port: 5005,
            useTLS: false,
            basePath: "/music",
            username: "tester"
        )
        let resolver = EndpointResolver(tcpProbe: { _, _, _ in true })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockWebDAVURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        let capturedAuth = AuthHeaderBox()
        MockWebDAVURLProtocol.handler = { request in
            capturedAuth.set(request.value(forHTTPHeaderField: "Authorization"))
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 206,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Range": "bytes 0-1/10"]
            )!
            return (response, Data([0x01, 0x02]))
        }

        let creds = ServerCredentials(username: "tester", password: "secret")
        let provider = WebDAVProvider(
            profile: profile,
            endpointResolver: resolver,
            keychainStore: StaticCredentialStore(creds),
            urlSession: mockSession
        )
        _ = try await provider.readRange(path: "/music/a.flac", offset: 0, length: 2)
        let expected = "Basic " + Data("tester:secret".utf8).base64EncodedString()
        XCTAssertEqual(capturedAuth.value, expected)
    }

    // MARK: - Pinned TLS HTTP/1.1 & Error Diagnostics Tests

    func testPinnedTLSParseResponseHead() throws {
        let raw = "HTTP/1.1 207 Multi-Status\r\nContent-Type: application/xml; charset=utf-8\r\nTransfer-Encoding: chunked\r\nAccept-Ranges: bytes\r\n"
        let head = try PinnedTLSHTTPClient.parseResponseHead(Data(raw.utf8))
        XCTAssertEqual(head.statusCode, 207)
        XCTAssertTrue(head.isChunked)
        XCTAssertNil(head.contentLength)
        XCTAssertEqual(head.headers["accept-ranges"], "bytes")
        XCTAssertEqual(head.headers["content-type"], "application/xml; charset=utf-8")
    }

    func testPinnedTLSDecodeChunkedBody() throws {
        let raw = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        let decoded = try PinnedTLSHTTPClient.decodeChunkedBody(Data(raw.utf8))
        XCTAssertEqual(String(data: decoded, encoding: .utf8), "hello world")

        // Partial chunk should return remainder cleanly without throwing
        let partial = "5\r\nhello\r\n6\r\n wo"
        let step = try PinnedTLSHTTPClient.decodeAvailableChunks(Data(partial.utf8))
        XCTAssertEqual(String(data: step.decoded, encoding: .utf8), "hello")
        XCTAssertFalse(step.finished)
        XCTAssertEqual(String(data: step.remainder, encoding: .utf8), "6\r\n wo")

        // Slice with non-zero startIndex must decode safely
        let prefixed = Data("XXX5\r\nhello\r\n0\r\n\r\n".utf8)
        let slice = prefixed[3...]
        let sliced = try PinnedTLSHTTPClient.decodeAvailableChunks(slice)
        XCTAssertEqual(String(data: sliced.decoded, encoding: .utf8), "hello")
        XCTAssertTrue(sliced.finished)
    }

    func testMapNetworkErrorEnrichesTLS1200() {
        let plainHTTPError = URLError(
            .secureConnectionFailed,
            userInfo: ["_kCFStreamErrorCodeKey": NSNumber(value: Int32(-9800))]
        )
        let mappedHTTP = WebDAVProvider.mapNetworkError(plainHTTPError)
        if case .connectionFailed(let detail) = mappedHTTP {
            XCTAssertTrue(detail.contains("-1200"))
            XCTAssertTrue(detail.contains("-9800"))
            XCTAssertTrue(detail.contains("HTTP"))
        } else {
            XCTFail("Expected .connectionFailed, got \(mappedHTTP)")
        }

        let certError = URLError(
            .secureConnectionFailed,
            userInfo: ["_kCFStreamErrorCodeKey": NSNumber(value: Int32(-9807))]
        )
        let mappedCert = WebDAVProvider.mapNetworkError(certError)
        if case .connectionFailed(let detail) = mappedCert {
            XCTAssertTrue(detail.contains("-9807"))
            XCTAssertTrue(detail.contains("信任自簽憑證"))
        } else {
            XCTFail("Expected .connectionFailed, got \(mappedCert)")
        }

        // TLS errors must NOT trigger spin-up retry in EndpointResolver
        XCTAssertFalse(EndpointResolver.isTransientWakeError(mappedHTTP))
        XCTAssertFalse(EndpointResolver.isTransientWakeError(mappedCert))
        XCTAssertFalse(EndpointResolver.isTransientWakeError(URLError(.secureConnectionFailed)))
        XCTAssertFalse(EndpointResolver.isTransientWakeError(RemoteProviderError.tlsUntrusted(host: "a", port: 5006, sha256: nil)))
        XCTAssertTrue(EndpointResolver.isTransientWakeError(RemoteProviderError.timeout))
    }
}

private final class AuthHeaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String?
    var value: String? { lock.withLock { storage } }
    func set(_ v: String?) { lock.withLock { storage = v } }
}

// MARK: - Test Helpers

private final class StateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RemoteConnectionState] = []

    var states: [RemoteConnectionState] {
        lock.withLock { storage }
    }

    func append(_ state: RemoteConnectionState) {
        lock.withLock { storage.append(state) }
    }
}

private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class MockWebDAVURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

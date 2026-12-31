import Core
import Foundation
import os
import Security

/// WebDAV `RemoteMediaProvider` tuned for Synology DS223 (DSM 7.x, ports 5005 HTTP / 5006 HTTPS).
/// Supports `PROPFIND` directory listing, HTTP `Range` byte-streaming with `206` verification,
/// Basic/Digest authentication from `KeychainStore`, and per-host SHA-256 certificate pinning.
public actor WebDAVProvider: RemoteMediaProvider {
    public nonisolated let profile: ServerProfile

    private let endpointResolver: EndpointResolver
    private let keychainStore: any ServerCredentialStoring
    private let tlsTrustPolicy: PerHostTLSTrustPolicy
    private let xmlParser: PropfindXMLParser
    private let session: URLSession
    private let sessionDelegate: WebDAVSessionDelegate?
    private let stateHandler: RemoteConnectionStateHandler?
    private let logger = Logger(subsystem: "com.symfonium.ios", category: "WebDAVProvider")

    private var cachedEndpoint: ResolvedEndpoint?
    private var usePinnedTLSFallback = false
    private var lastPinnedCertSHA256: String?

    private static let propfindRequestBody: Data = Data(
        """
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:getcontenttype/>
            <D:getetag/>
            <D:resourcetype/>
          </D:prop>
        </D:propfind>
        """.utf8
    )

    public init(
        profile: ServerProfile,
        endpointResolver: EndpointResolver = EndpointResolver(),
        keychainStore: any ServerCredentialStoring = KeychainStore(),
        tlsTrustPolicy: PerHostTLSTrustPolicy = PerHostTLSTrustPolicy(),
        xmlParser: PropfindXMLParser = PropfindXMLParser(),
        urlSession: URLSession? = nil,
        onStateChange: RemoteConnectionStateHandler? = nil
    ) {
        self.profile = profile
        self.endpointResolver = endpointResolver
        self.keychainStore = keychainStore
        self.tlsTrustPolicy = tlsTrustPolicy
        self.xmlParser = xmlParser
        self.stateHandler = onStateChange

        if let urlSession {
            self.session = urlSession
            self.sessionDelegate = nil
        } else {
            let delegate = WebDAVSessionDelegate(
                profile: profile,
                keychainStore: keychainStore,
                tlsTrustPolicy: tlsTrustPolicy
            )
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = max(15.0, profile.connectionTimeoutSeconds)
            config.timeoutIntervalForResource = max(60.0, profile.connectionTimeoutSeconds * 4.0)
            config.httpMaximumConnectionsPerHost = profile.maxConcurrentConnections
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            self.sessionDelegate = delegate
            self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }
    }

    deinit {
        sessionDelegate?.clearPendingError()
        if sessionDelegate != nil {
            session.invalidateAndCancel()
        }
    }

    // MARK: - RemoteMediaProvider

    public func testConnection() async throws -> ServerCapabilities {
        let endpoint = try await resolveEndpoint(forceRefresh: true)
        stateHandler?(.connecting)

        let rawTarget = profile.effectiveLibraryFolders.first?.path ?? profile.basePath
        let targetPath = RemotePathUtilities.normalizePath(rawTarget)
        let (_, response) = try await performPropfind(
            endpoint: endpoint,
            path: targetPath,
            depth: "0"
        )

        let acceptRanges = response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() ?? ""
        let serverBanner = response.value(forHTTPHeaderField: "Server")
        let davHeader = response.value(forHTTPHeaderField: "DAV")
        let certFingerprint = lastPinnedCertSHA256 ?? sessionDelegate?.lastObservedCertificateSHA256

        stateHandler?(.connected(host: endpoint.host, usedFallback: endpoint.usedFallback))
        logger.debug("WebDAV connection verified (fallback=\(endpoint.usedFallback, privacy: .public))")

        return ServerCapabilities(
            supportsRangeRequests: acceptRanges.contains("bytes"),
            supportsDirectoryListing: true,
            supportsStreaming: true,
            serverBanner: serverBanner,
            protocolVersion: davHeader.map { "WebDAV (\($0))" } ?? "WebDAV",
            resolvedHost: endpoint.host,
            usedFallbackHost: endpoint.usedFallback,
            tlsFingerprintSHA256: certFingerprint
        )
    }

    public func listDirectory(path: String) async throws -> [RemoteFileEntry] {
        let endpoint = try await resolveEndpoint(forceRefresh: false)
        let normalizedPath = RemotePathUtilities.normalizePath(path)
        let (data, _) = try await performPropfind(endpoint: endpoint, path: normalizedPath, depth: "1")

        let parsed = try xmlParser.parse(
            data: data,
            requestPath: normalizedPath,
            excludeRequestPath: true
        )

        return parsed
            .filter { !RemotePathUtilities.isIgnored(name: $0.name, patterns: profile.ignoredDirectoryPatterns) }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    public func stat(path: String) async throws -> RemoteFileEntry {
        let endpoint = try await resolveEndpoint(forceRefresh: false)
        let normalizedPath = RemotePathUtilities.normalizePath(path)
        let (data, _) = try await performPropfind(endpoint: endpoint, path: normalizedPath, depth: "0")

        let entries = try xmlParser.parse(
            data: data,
            requestPath: normalizedPath,
            excludeRequestPath: false
        )
        guard let first = entries.first else {
            throw RemoteProviderError.notFound(path: normalizedPath)
        }
        return first
    }

    public func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        guard let clamped = try RemotePathUtilities.clampByteRange(offset: offset, length: length, totalSize: nil) else {
            return Data()
        }

        let endpoint = try await resolveEndpoint(forceRefresh: false)
        let url = try makeURL(endpoint: endpoint, path: path)
        let encodedPath = RemotePathUtilities.percentEncodePath(path)
        let rangeHeader = "bytes=\(clamped.start)-\(clamped.end)"

        if usePinnedTLSFallback {
            return try await performPinnedReadRange(
                endpoint: endpoint,
                encodedPath: encodedPath,
                rangeHeader: rangeHeader,
                length: length,
                path: path
            )
        }

        return try await endpointResolver.executeWithSpinUpRetry(
            timeoutSeconds: profile.connectionTimeoutSeconds,
            onStateChange: stateHandler
        ) { [self, session, sessionDelegate, profile, keychainStore] attemptTimeout in
            var request = URLRequest(url: url, timeoutInterval: attemptTimeout)
            request.httpMethod = "GET"
            request.setValue(rangeHeader, forHTTPHeaderField: "Range")
            Self.applyBasicAuthIfAvailable(to: &request, profile: profile, keychainStore: keychainStore)

            sessionDelegate?.clearPendingError()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                if let tlsError = sessionDelegate?.takePendingError() {
                    throw tlsError
                }
                if await self.shouldAttemptPinnedTLSFallback(for: error) {
                    return try await self.recoverReadRangeViaPinnedTLS(
                        originalError: error,
                        endpoint: endpoint,
                        encodedPath: encodedPath,
                        rangeHeader: rangeHeader,
                        length: length,
                        path: path,
                        timeout: attemptTimeout
                    )
                }
                throw Self.mapNetworkError(error)
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw RemoteProviderError.connectionFailed("Non-HTTP response received.")
            }

            switch httpResponse.statusCode {
            case 206:
                return data.count > length ? Data(data.prefix(length)) : data
            case 200:
                throw RemoteProviderError.rangeNotSupported
            case 416:
                return Data()
            case 401, 403:
                throw RemoteProviderError.authenticationFailed(nil)
            case 404:
                throw RemoteProviderError.notFound(path: path)
            default:
                throw RemoteProviderError.serverError(statusCode: httpResponse.statusCode, message: nil)
            }
        }
    }

    public func openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error> {
        guard offset >= 0 else {
            throw RemoteProviderError.invalidRange(offset: offset, length: 0)
        }

        let endpoint = try await resolveEndpoint(forceRefresh: false)
        let url = try makeURL(endpoint: endpoint, path: path)
        let encodedPath = RemotePathUtilities.percentEncodePath(path)
        let timeout = max(15.0, profile.connectionTimeoutSeconds)

        if usePinnedTLSFallback {
            return try await openPinnedReadStream(
                endpoint: endpoint,
                encodedPath: encodedPath,
                offset: offset,
                path: path,
                timeout: timeout
            )
        }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        Self.applyBasicAuthIfAvailable(to: &request, profile: profile, keychainStore: keychainStore)

        sessionDelegate?.clearPendingError()
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            if let tlsError = sessionDelegate?.takePendingError() {
                throw tlsError
            }
            if shouldAttemptPinnedTLSFallback(for: error) {
                return try await recoverReadStreamViaPinnedTLS(
                    originalError: error,
                    endpoint: endpoint,
                    encodedPath: encodedPath,
                    offset: offset,
                    path: path,
                    timeout: timeout
                )
            }
            throw Self.mapNetworkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw RemoteProviderError.connectionFailed("Non-HTTP response received.")
        }

        switch httpResponse.statusCode {
        case 206:
            break
        case 200 where offset == 0:
            break
        case 200:
            throw RemoteProviderError.rangeNotSupported
        case 401, 403:
            throw RemoteProviderError.authenticationFailed(nil)
        case 404:
            throw RemoteProviderError.notFound(path: path)
        default:
            throw RemoteProviderError.serverError(statusCode: httpResponse.statusCode, message: nil)
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var buffer = Data()
                let chunkSize = 64 * 1024
                buffer.reserveCapacity(chunkSize)

                do {
                    for try await byte in bytes {
                        if Task.isCancelled {
                            continuation.finish(throwing: RemoteProviderError.cancelled)
                            return
                        }
                        buffer.append(byte)
                        if buffer.count >= chunkSize {
                            continuation.yield(buffer)
                            buffer.removeAll(keepingCapacity: true)
                        }
                    }
                    if !buffer.isEmpty {
                        continuation.yield(buffer)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.mapNetworkError(error))
                }
            }

            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    // MARK: - Private Helpers

    private func resolveEndpoint(forceRefresh: Bool) async throws -> ResolvedEndpoint {
        if !forceRefresh, let cachedEndpoint {
            return cachedEndpoint
        }
        let resolved = try await endpointResolver.resolve(profile: profile, onStateChange: stateHandler)
        cachedEndpoint = resolved
        return resolved
    }

    private func performPropfind(
        endpoint: ResolvedEndpoint,
        path: String,
        depth: String
    ) async throws -> (Data, HTTPURLResponse) {
        let url = try makeURL(endpoint: endpoint, path: path)
        let encodedPath = RemotePathUtilities.percentEncodePath(path)

        if usePinnedTLSFallback {
            return try await performPinnedPropfind(
                endpoint: endpoint,
                url: url,
                encodedPath: encodedPath,
                path: path,
                depth: depth,
                timeout: max(15.0, profile.connectionTimeoutSeconds)
            )
        }

        return try await endpointResolver.executeWithSpinUpRetry(
            timeoutSeconds: profile.connectionTimeoutSeconds,
            onStateChange: stateHandler
        ) { [self, session, sessionDelegate, profile, keychainStore] attemptTimeout in
            var request = URLRequest(url: url, timeoutInterval: attemptTimeout)
            request.httpMethod = "PROPFIND"
            request.httpBody = Self.propfindRequestBody
            request.setValue(depth, forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            Self.applyBasicAuthIfAvailable(to: &request, profile: profile, keychainStore: keychainStore)

            sessionDelegate?.clearPendingError()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                if let tlsError = sessionDelegate?.takePendingError() {
                    throw tlsError
                }
                if await self.shouldAttemptPinnedTLSFallback(for: error) {
                    return try await self.recoverPropfindViaPinnedTLS(
                        originalError: error,
                        endpoint: endpoint,
                        url: url,
                        encodedPath: encodedPath,
                        path: path,
                        depth: depth,
                        timeout: attemptTimeout
                    )
                }
                throw Self.mapNetworkError(error)
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw RemoteProviderError.connectionFailed("Non-HTTP response received.")
            }

            switch httpResponse.statusCode {
            case 200...299:
                return (data, httpResponse)
            case 401, 403:
                throw RemoteProviderError.authenticationFailed(nil)
            case 404:
                throw RemoteProviderError.notFound(path: path)
            default:
                throw RemoteProviderError.serverError(statusCode: httpResponse.statusCode, message: nil)
            }
        }
    }

    // MARK: - Pinned TLS (Network.framework) Fallback

    private func shouldAttemptPinnedTLSFallback(for error: Error) -> Bool {
        guard profile.useTLS, sessionDelegate != nil else { return false }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .secureConnectionFailed,
             .serverCertificateUntrusted,
             .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return true
        default:
            return false
        }
    }

    private func shouldUsePinnedTransport(for endpoint: ResolvedEndpoint) -> Bool {
        if profile.allowSelfSignedForHost {
            return true
        }
        return (try? tlsTrustPolicy.trustedSHA256(forHost: endpoint.host, port: endpoint.port)) != nil
    }

    private func makePinnedHeaders(extra: [String: String]) -> [String: String] {
        var headers = extra
        if let creds = try? keychainStore.loadCredentials(forServerID: profile.id),
           !creds.username.isEmpty {
            let tokenData = Data("\(creds.username):\(creds.password)".utf8)
            headers["Authorization"] = "Basic \(tokenData.base64EncodedString())"
        }
        return headers
    }

    private func markPinnedTLSActive(certSHA256: String?) {
        usePinnedTLSFallback = true
        if let certSHA256, !certSHA256.isEmpty {
            lastPinnedCertSHA256 = certSHA256
        }
    }

    private func diagnoseTLSFailure(
        originalError: Error,
        endpoint: ResolvedEndpoint,
        timeout: TimeInterval
    ) async -> RemoteProviderError {
        let probe = await PinnedTLSHTTPClient.probeTLS(
            host: endpoint.host,
            port: endpoint.port,
            timeout: min(timeout, 10.0)
        )
        if probe.looksLikePlainHTTP {
            let code = probe.osStatus ?? 0
            return .connectionFailed("TLS 交握失敗 (-1200 / OSStatus \(code))：此連接埠似乎是 HTTP 而非 HTTPS，請關閉「使用 HTTPS」或確認連接埠（Synology 預設 HTTP 5005 / HTTPS 5006）。")
        }
        if let sha = probe.certificateSHA256, !sha.isEmpty {
            return .tlsUntrusted(host: endpoint.host, port: endpoint.port, sha256: sha)
        }
        return Self.mapNetworkError(originalError, osStatusHint: probe.osStatus)
    }

    private func recoverPropfindViaPinnedTLS(
        originalError: Error,
        endpoint: ResolvedEndpoint,
        url: URL,
        encodedPath: String,
        path: String,
        depth: String,
        timeout: TimeInterval
    ) async throws -> (Data, HTTPURLResponse) {
        guard shouldUsePinnedTransport(for: endpoint) else {
            throw await diagnoseTLSFailure(originalError: originalError, endpoint: endpoint, timeout: timeout)
        }
        let result = try await performPinnedPropfind(
            endpoint: endpoint,
            url: url,
            encodedPath: encodedPath,
            path: path,
            depth: depth,
            timeout: timeout
        )
        markPinnedTLSActive(certSHA256: lastPinnedCertSHA256)
        return result
    }

    private func performPinnedPropfind(
        endpoint: ResolvedEndpoint,
        url: URL,
        encodedPath: String,
        path: String,
        depth: String,
        timeout: TimeInterval
    ) async throws -> (Data, HTTPURLResponse) {
        logger.debug("Using pinned Network.framework TLS transport for WebDAV PROPFIND")
        let response = try await PinnedTLSHTTPClient.performRequest(
            method: "PROPFIND",
            host: endpoint.host,
            port: endpoint.port,
            encodedPath: encodedPath,
            headers: makePinnedHeaders(extra: [
                "Depth": depth,
                "Content-Type": "application/xml; charset=utf-8"
            ]),
            body: Self.propfindRequestBody,
            profile: profile,
            tlsTrustPolicy: tlsTrustPolicy,
            timeout: timeout
        )
        markPinnedTLSActive(certSHA256: response.certificateSHA256)

        guard let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: response.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        ) else {
            throw RemoteProviderError.connectionFailed("Failed to construct HTTP response.")
        }

        switch response.statusCode {
        case 200...299:
            return (response.body, httpResponse)
        case 401, 403:
            let authHeader = response.header("www-authenticate")?.lowercased() ?? ""
            if authHeader.contains("digest") {
                throw RemoteProviderError.authenticationFailed("帳號或密碼驗證失敗（伺服器要求 Digest 驗證，請確認 Synology WebDAV 允許 Basic 驗證或檢查帳密）。")
            }
            throw RemoteProviderError.authenticationFailed(nil)
        case 404:
            throw RemoteProviderError.notFound(path: path)
        default:
            throw RemoteProviderError.serverError(statusCode: response.statusCode, message: nil)
        }
    }

    private func recoverReadRangeViaPinnedTLS(
        originalError: Error,
        endpoint: ResolvedEndpoint,
        encodedPath: String,
        rangeHeader: String,
        length: Int,
        path: String,
        timeout: TimeInterval
    ) async throws -> Data {
        guard shouldUsePinnedTransport(for: endpoint) else {
            throw await diagnoseTLSFailure(originalError: originalError, endpoint: endpoint, timeout: timeout)
        }
        return try await performPinnedReadRange(
            endpoint: endpoint,
            encodedPath: encodedPath,
            rangeHeader: rangeHeader,
            length: length,
            path: path
        )
    }

    private func performPinnedReadRange(
        endpoint: ResolvedEndpoint,
        encodedPath: String,
        rangeHeader: String,
        length: Int,
        path: String
    ) async throws -> Data {
        let response = try await PinnedTLSHTTPClient.performRequest(
            method: "GET",
            host: endpoint.host,
            port: endpoint.port,
            encodedPath: encodedPath,
            headers: makePinnedHeaders(extra: ["Range": rangeHeader]),
            body: nil,
            profile: profile,
            tlsTrustPolicy: tlsTrustPolicy,
            timeout: max(15.0, profile.connectionTimeoutSeconds)
        )
        markPinnedTLSActive(certSHA256: response.certificateSHA256)

        switch response.statusCode {
        case 206:
            return response.body.count > length ? Data(response.body.prefix(length)) : response.body
        case 200:
            throw RemoteProviderError.rangeNotSupported
        case 416:
            return Data()
        case 401, 403:
            throw RemoteProviderError.authenticationFailed(nil)
        case 404:
            throw RemoteProviderError.notFound(path: path)
        default:
            throw RemoteProviderError.serverError(statusCode: response.statusCode, message: nil)
        }
    }

    private func recoverReadStreamViaPinnedTLS(
        originalError: Error,
        endpoint: ResolvedEndpoint,
        encodedPath: String,
        offset: Int64,
        path: String,
        timeout: TimeInterval
    ) async throws -> AsyncThrowingStream<Data, Error> {
        guard shouldUsePinnedTransport(for: endpoint) else {
            throw await diagnoseTLSFailure(originalError: originalError, endpoint: endpoint, timeout: timeout)
        }
        return try await openPinnedReadStream(
            endpoint: endpoint,
            encodedPath: encodedPath,
            offset: offset,
            path: path,
            timeout: timeout
        )
    }

    private func openPinnedReadStream(
        endpoint: ResolvedEndpoint,
        encodedPath: String,
        offset: Int64,
        path: String,
        timeout: TimeInterval
    ) async throws -> AsyncThrowingStream<Data, Error> {
        var extra: [String: String] = [:]
        if offset > 0 {
            extra["Range"] = "bytes=\(offset)-"
        }
        let (response, stream) = try await PinnedTLSHTTPClient.openReadStream(
            host: endpoint.host,
            port: endpoint.port,
            encodedPath: encodedPath,
            headers: makePinnedHeaders(extra: extra),
            profile: profile,
            tlsTrustPolicy: tlsTrustPolicy,
            timeout: timeout
        )
        markPinnedTLSActive(certSHA256: response.certificateSHA256)

        switch response.statusCode {
        case 206:
            return stream
        case 200 where offset == 0:
            return stream
        case 200:
            throw RemoteProviderError.rangeNotSupported
        case 401, 403:
            throw RemoteProviderError.authenticationFailed(nil)
        case 404:
            throw RemoteProviderError.notFound(path: path)
        default:
            throw RemoteProviderError.serverError(statusCode: response.statusCode, message: nil)
        }
    }

    private func makeURL(endpoint: ResolvedEndpoint, path: String) throws -> URL {
        var components = URLComponents()
        components.scheme = profile.useTLS ? "https" : "http"
        components.host = endpoint.host
        components.port = endpoint.port
        components.percentEncodedPath = RemotePathUtilities.percentEncodePath(path)

        guard let url = components.url else {
            throw RemoteProviderError.invalidURL("\(endpoint.host):\(endpoint.port)\(path)")
        }
        return url
    }

    private static func applyBasicAuthIfAvailable(
        to request: inout URLRequest,
        profile: ServerProfile,
        keychainStore: any ServerCredentialStoring
    ) {
        guard let creds = try? keychainStore.loadCredentials(forServerID: profile.id),
              !creds.username.isEmpty else {
            return
        }
        let tokenData = Data("\(creds.username):\(creds.password)".utf8)
        request.setValue("Basic \(tokenData.base64EncodedString())", forHTTPHeaderField: "Authorization")
    }

    static func mapNetworkError(_ error: Error, osStatusHint: Int32? = nil) -> RemoteProviderError {
        if let providerError = error as? RemoteProviderError {
            return providerError
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return .timeout
            case .cancelled:
                return .cancelled
            case .userAuthenticationRequired:
                return .authenticationFailed(nil)
            case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot:
                return .tlsUntrusted(host: "", port: 0, sha256: nil)
            case .secureConnectionFailed:
                let nsError = urlError as NSError
                let streamCode = (nsError.userInfo["_kCFStreamErrorCodeKey"] as? NSNumber)?.int32Value
                    ?? ((nsError.userInfo[NSUnderlyingErrorKey] as? NSError)?.code).map(Int32.init)
                    ?? osStatusHint
                let codeSuffix = streamCode.map { " (-1200 / OSStatus \($0))" } ?? " (-1200)"
                let hint: String
                if let streamCode {
                    if PinnedTLSHTTPClient.isLikelyPlainHTTPStatus(streamCode) {
                        hint = "此連接埠可能是 HTTP 而非 HTTPS，請確認埠號（Synology 預設 HTTP 5005 / HTTPS 5006）。"
                    } else if [-9807, -9812, -9813, -9814, -9847, -9848].contains(streamCode) {
                        hint = "請開啟「信任自簽憑證」並重試連線。"
                    } else if [-9836, -9824, -9829, -9858].contains(streamCode) {
                        hint = "TLS 版本或加密套件不相容，請檢查 DSM 安全性 → TLS/SSL 設定檔。"
                    } else {
                        hint = "請確認「使用 HTTPS」與「信任自簽憑證」設定是否正確。"
                    }
                } else {
                    hint = "請確認「使用 HTTPS」與「信任自簽憑證」設定是否正確（Synology 預設 HTTP 5005 / HTTPS 5006）。"
                }
                return .connectionFailed("TLS 連線失敗\(codeSuffix)：\(urlError.localizedDescription)。\(hint)")
            default:
                return .connectionFailed(urlError.localizedDescription)
            }
        }
        return .connectionFailed(error.localizedDescription)
    }
}

/// Handles Basic/Digest HTTP authentication challenges and per-host SHA-256 certificate pinning
/// / self-signed TOFU trust for both session-level and task-level URLSession delegate callbacks.
private final class WebDAVSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let profile: ServerProfile
    private let keychainStore: any ServerCredentialStoring
    private let tlsTrustPolicy: PerHostTLSTrustPolicy
    private let pendingErrorLock = OSAllocatedUnfairLock<RemoteProviderError?>(initialState: nil)
    private let lastCertLock = OSAllocatedUnfairLock<String?>(initialState: nil)

    init(
        profile: ServerProfile,
        keychainStore: any ServerCredentialStoring,
        tlsTrustPolicy: PerHostTLSTrustPolicy
    ) {
        self.profile = profile
        self.keychainStore = keychainStore
        self.tlsTrustPolicy = tlsTrustPolicy
    }

    var lastObservedCertificateSHA256: String? {
        lastCertLock.withLock { $0 }
    }

    func clearPendingError() {
        pendingErrorLock.withLock { $0 = nil }
    }

    func takePendingError() -> RemoteProviderError? {
        pendingErrorLock.withLock { error in
            let captured = error
            error = nil
            return captured
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = handleChallenge(challenge)
        completionHandler(disposition, credential)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let (disposition, credential) = handleChallenge(challenge)
        completionHandler(disposition, credential)
    }

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod

        if method == NSURLAuthenticationMethodServerTrust,
           let serverTrust = challenge.protectionSpace.serverTrust {
            let host = challenge.protectionSpace.host
            let port = challenge.protectionSpace.port

            let presentedSHA256: String?
            if let chain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
               let leaf = chain.first {
                let sha = PerHostTLSTrustPolicy.sha256Hex(of: leaf)
                presentedSHA256 = sha
                lastCertLock.withLock { $0 = sha }
            } else {
                presentedSHA256 = nil
            }

            // If user explicitly allowed self-signed certs for this host:
            // still honor an existing SHA-256 pin if present, otherwise accept the host certificate.
            if profile.useTLS && profile.allowSelfSignedForHost {
                if let pinned = try? tlsTrustPolicy.trustedSHA256(forHost: host, port: port),
                   let presentedSHA256,
                   pinned != presentedSHA256 {
                    pendingErrorLock.withLock {
                        $0 = .tlsUntrusted(host: host, port: port, sha256: presentedSHA256)
                    }
                    return (.cancelAuthenticationChallenge, nil)
                }
                return (.useCredential, URLCredential(trust: serverTrust))
            }

            // If pinning is enabled, validate against Keychain SHA-256 pin.
            if profile.useTLS && profile.pinSelfSignedTLS {
                let decision = tlsTrustPolicy.evaluateServerTrust(serverTrust, forHost: host, port: port)
                switch decision {
                case .trusted:
                    return (.useCredential, URLCredential(trust: serverTrust))
                case .untrusted(_, let sha):
                    pendingErrorLock.withLock {
                        $0 = .tlsUntrusted(host: host, port: port, sha256: sha ?? presentedSHA256)
                    }
                    return (.cancelAuthenticationChallenge, nil)
                }
            }

            // Default trust check: if system trust fails, surface fingerprint so UI can offer TOFU pinning.
            if profile.useTLS {
                var cfError: CFError?
                if SecTrustEvaluateWithError(serverTrust, &cfError) {
                    return (.performDefaultHandling, nil)
                }
                pendingErrorLock.withLock {
                    $0 = .tlsUntrusted(host: host, port: port, sha256: presentedSHA256)
                }
                return (.cancelAuthenticationChallenge, nil)
            }

            return (.performDefaultHandling, nil)
        }

        if method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest {
            guard challenge.previousFailureCount == 0,
                  let creds = try? keychainStore.loadCredentials(forServerID: profile.id) else {
                return (.cancelAuthenticationChallenge, nil)
            }
            let credential = URLCredential(
                user: creds.username,
                password: creds.password,
                persistence: .forSession
            )
            return (.useCredential, credential)
        }

        return (.performDefaultHandling, nil)
    }
}

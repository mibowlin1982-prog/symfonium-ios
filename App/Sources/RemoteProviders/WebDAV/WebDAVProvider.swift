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
        let certFingerprint = sessionDelegate?.lastObservedCertificateSHA256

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

        return try await endpointResolver.executeWithSpinUpRetry(
            timeoutSeconds: profile.connectionTimeoutSeconds,
            onStateChange: stateHandler
        ) { [session, sessionDelegate, profile, keychainStore] attemptTimeout in
            var request = URLRequest(url: url, timeoutInterval: attemptTimeout)
            request.httpMethod = "GET"
            request.setValue("bytes=\(clamped.start)-\(clamped.end)", forHTTPHeaderField: "Range")
            Self.applyBasicAuthIfAvailable(to: &request, profile: profile, keychainStore: keychainStore)

            sessionDelegate?.clearPendingError()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                if let tlsError = sessionDelegate?.takePendingError() {
                    throw tlsError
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
        let timeout = max(15.0, profile.connectionTimeoutSeconds)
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

        return try await endpointResolver.executeWithSpinUpRetry(
            timeoutSeconds: profile.connectionTimeoutSeconds,
            onStateChange: stateHandler
        ) { [session, sessionDelegate, profile, keychainStore] attemptTimeout in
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

    private static func mapNetworkError(_ error: Error) -> RemoteProviderError {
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
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handleChallenge(challenge)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        handleChallenge(challenge)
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

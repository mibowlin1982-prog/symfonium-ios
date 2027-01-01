import Core
import Foundation
import Network
import os
import Security

/// Result of a low-level HTTP/1.1 response received over `PinnedTLSHTTPClient`.
struct PinnedHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
    let certificateSHA256: String?

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// Diagnostic result returned by `PinnedTLSHTTPClient.probeTLS`.
struct TLSProbeResult: Sendable {
    let certificateSHA256: String?
    let handshakeSucceeded: Bool
    let osStatus: Int32?
    let errorDescription: String?
    let looksLikePlainHTTP: Bool
}

/// Minimal HTTP/1.1 client backed by `Network.framework` (`NWConnection` + `NWProtocolTLS.Options`).
///
/// Used strictly as a fallback when `URLSession` aborts a user-trusted or SHA-256-pinned HTTPS
/// WebDAV connection with `NSURLErrorSecureConnectionFailed` (`-1200`) — for example, when ATS
/// rejects a raw public IP's self-signed Synology DSM certificate or non-PFS cipher suite.
/// Does NOT rely on `NSAllowsArbitraryLoads` and strictly enforces Keychain SHA-256 pins when present.
enum PinnedTLSHTTPClient {

    // MARK: - TLS Diagnostic Probe

    static func probeTLS(
        host: String,
        port: Int,
        timeout: TimeInterval
    ) async -> TLSProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return TLSProbeResult(
                certificateSHA256: nil,
                handshakeSucceeded: false,
                osStatus: nil,
                errorDescription: "Invalid port \(port)",
                looksLikePlainHTTP: false
            )
        }

        let certBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        let queue = DispatchQueue(label: "com.olien.player.tls-probe")
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
               let leaf = chain.first {
                let sha = PerHostTLSTrustPolicy.sha256Hex(of: leaf)
                certBox.withLock { $0 = sha }
            }
            // Allow handshake to complete purely to read the certificate fingerprint during probing;
            // no credentials or application requests are ever transmitted over this probe connection.
            complete(true)
        }, queue)

        let parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        let connBox = SendableNWConnection(connection)
        let effectiveTimeout = max(5.0, min(timeout, 15.0))

        let result: TLSProbeResult = await withCheckedContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(succeeded: Bool, error: NWError?) {
                let shouldResume = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                connBox.connection.cancel()

                let sha = certBox.withLock { $0 }
                let status = extractOSStatus(from: error)
                let looksPlainHTTP = status.map(isLikelyPlainHTTPStatus) ?? false
                continuation.resume(returning: TLSProbeResult(
                    certificateSHA256: sha,
                    handshakeSucceeded: succeeded,
                    osStatus: status,
                    errorDescription: error?.localizedDescription,
                    looksLikePlainHTTP: looksPlainHTTP
                ))
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(succeeded: true, error: nil)
                case .failed(let error):
                    finish(succeeded: false, error: error)
                case .cancelled:
                    finish(succeeded: false, error: nil)
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + effectiveTimeout) {
                finish(succeeded: false, error: nil)
            }
        }

        return result
    }

    // MARK: - HTTP/1.1 Request Execution

    static func performRequest(
        method: String,
        host: String,
        port: Int,
        encodedPath: String,
        headers: [String: String],
        body: Data?,
        profile: ServerProfile,
        tlsTrustPolicy: PerHostTLSTrustPolicy,
        timeout: TimeInterval
    ) async throws -> PinnedHTTPResponse {
        let (connection, connBox, queue, certBox, tlsErrorBox) = try makePinnedConnection(
            host: host,
            port: port,
            profile: profile,
            tlsTrustPolicy: tlsTrustPolicy
        )
        defer { connBox.connection.cancel() }

        try await waitUntilReady(
            connection: connection,
            connBox: connBox,
            queue: queue,
            timeout: timeout,
            tlsErrorBox: tlsErrorBox
        )

        let requestData = buildHTTPRequest(
            method: method,
            host: host,
            port: port,
            encodedPath: encodedPath,
            headers: headers,
            body: body
        )
        try await sendAll(requestData, on: connBox, queue: queue, timeout: timeout)

        // Read response headers first, then stop as soon as Content-Length (or chunked 0-terminator)
        // arrives rather than blocking until the server closes the TCP socket.
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        var sepRange: Range<Data.Index>?
        while sepRange == nil {
            let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
                sepRange = buffer.range(of: separator)
                if buffer.count > 64 * 1024 && sepRange == nil {
                    throw RemoteProviderError.connectionFailed("HTTP response headers exceeded 64 KB.")
                }
            }
            if isComplete && sepRange == nil {
                break
            }
        }
        let certSHA = certBox.withLock { $0 }

        guard let separatorRange = sepRange else {
            throw RemoteProviderError.connectionFailed("Invalid HTTP response from \(host):\(port).")
        }

        let headData = buffer[buffer.startIndex..<separatorRange.lowerBound]
        var bodyData = Data(buffer[separatorRange.upperBound...])
        let parsedHead = try parseResponseHead(headData)

        let decodedBody: Data
        if parsedHead.isChunked {
            var finished = false
            var output = Data()
            while !finished {
                let (chunkDecoded, isDone, remainder) = try decodeAvailableChunks(bodyData)
                if !chunkDecoded.isEmpty { output.append(chunkDecoded) }
                bodyData = remainder
                if isDone {
                    finished = true
                    break
                }
                let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
                if let chunk, !chunk.isEmpty {
                    bodyData.append(chunk)
                }
                if isComplete {
                    let (tailDecoded, _, _) = try decodeAvailableChunks(bodyData)
                    if !tailDecoded.isEmpty { output.append(tailDecoded) }
                    break
                }
            }
            decodedBody = output
        } else if let contentLength = parsedHead.contentLength, contentLength >= 0 {
            while bodyData.count < contentLength {
                let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
                if let chunk, !chunk.isEmpty {
                    bodyData.append(chunk)
                }
                if isComplete { break }
            }
            decodedBody = bodyData.count > contentLength ? Data(bodyData.prefix(contentLength)) : bodyData
        } else {
            while true {
                let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
                if let chunk, !chunk.isEmpty {
                    bodyData.append(chunk)
                }
                if isComplete { break }
            }
            decodedBody = bodyData
        }

        return PinnedHTTPResponse(
            statusCode: parsedHead.statusCode,
            headers: parsedHead.headers,
            body: decodedBody,
            certificateSHA256: certSHA
        )
    }

    static func openReadStream(
        host: String,
        port: Int,
        encodedPath: String,
        headers: [String: String],
        profile: ServerProfile,
        tlsTrustPolicy: PerHostTLSTrustPolicy,
        timeout: TimeInterval
    ) async throws -> (response: PinnedHTTPResponse, stream: AsyncThrowingStream<Data, Error>) {
        let (connection, connBox, queue, certBox, tlsErrorBox) = try makePinnedConnection(
            host: host,
            port: port,
            profile: profile,
            tlsTrustPolicy: tlsTrustPolicy
        )

        do {
            try await waitUntilReady(
                connection: connection,
                connBox: connBox,
                queue: queue,
                timeout: timeout,
                tlsErrorBox: tlsErrorBox
            )

            let requestData = buildHTTPRequest(
                method: "GET",
                host: host,
                port: port,
                encodedPath: encodedPath,
                headers: headers,
                body: nil
            )
            try await sendAll(requestData, on: connBox, queue: queue, timeout: timeout)

            var buffer = Data()
            let separator = Data("\r\n\r\n".utf8)
            var sepRange: Range<Data.Index>?
            while sepRange == nil {
                let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
                if let chunk, !chunk.isEmpty {
                    buffer.append(chunk)
                    sepRange = buffer.range(of: separator)
                    if buffer.count > 64 * 1024 && sepRange == nil {
                        throw RemoteProviderError.connectionFailed("HTTP response headers exceeded 64 KB.")
                    }
                }
                if isComplete && sepRange == nil {
                    throw RemoteProviderError.connectionFailed("Connection closed before HTTP headers completed.")
                }
            }

            let foundRange = sepRange!
            let headData = buffer[buffer.startIndex..<foundRange.lowerBound]
            let initialBody = Data(buffer[foundRange.upperBound...])
            let parsedHead = try parseResponseHead(headData)
            let responseMeta = PinnedHTTPResponse(
                statusCode: parsedHead.statusCode,
                headers: parsedHead.headers,
                body: Data(),
                certificateSHA256: certBox.withLock { $0 }
            )

            guard (200...299).contains(parsedHead.statusCode) else {
                connBox.connection.cancel()
                let empty = AsyncThrowingStream<Data, Error> { $0.finish() }
                return (responseMeta, empty)
            }

            let stream = AsyncThrowingStream<Data, Error> { continuation in
                let task = Task {
                    defer { connBox.connection.cancel() }
                    do {
                        if parsedHead.isChunked {
                            var pending = initialBody
                            while !Task.isCancelled {
                                let (decoded, finished, remainder) = try decodeAvailableChunks(pending)
                                pending = remainder
                                if !decoded.isEmpty {
                                    continuation.yield(decoded)
                                }
                                if finished { break }
                                let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
                                if let chunk, !chunk.isEmpty {
                                    pending.append(chunk)
                                }
                                if isComplete {
                                    let (tail, _, _) = try decodeAvailableChunks(pending)
                                    if !tail.isEmpty {
                                        continuation.yield(tail)
                                    }
                                    break
                                }
                            }
                        } else {
                            var remaining = parsedHead.contentLength
                            if !initialBody.isEmpty {
                                if let rem = remaining {
                                    let emitCount = min(rem, initialBody.count)
                                    if emitCount > 0 {
                                        continuation.yield(Data(initialBody.prefix(emitCount)))
                                        remaining = rem - emitCount
                                    }
                                } else {
                                    continuation.yield(initialBody)
                                }
                            }
                            while !Task.isCancelled {
                                if let rem = remaining, rem <= 0 { break }
                                let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
                                if let chunk, !chunk.isEmpty {
                                    if let rem = remaining {
                                        let emitCount = min(rem, chunk.count)
                                        if emitCount > 0 {
                                            continuation.yield(Data(chunk.prefix(emitCount)))
                                            remaining = rem - emitCount
                                        }
                                    } else {
                                        continuation.yield(chunk)
                                    }
                                }
                                if isComplete { break }
                            }
                        }
                        if Task.isCancelled {
                            continuation.finish(throwing: RemoteProviderError.cancelled)
                        } else {
                            continuation.finish()
                        }
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { @Sendable _ in
                    task.cancel()
                    connBox.connection.cancel()
                }
            }

            return (responseMeta, stream)
        } catch {
            connBox.connection.cancel()
            throw error
        }
    }

    // MARK: - HTTP Parsing & Encoding Helpers (Internal for Unit Testing)

    struct ParsedHTTPHead: Sendable, Equatable {
        let statusCode: Int
        let headers: [String: String]
        let contentLength: Int?
        let isChunked: Bool
    }

    static func parseResponseHead(_ headData: Data) throws -> ParsedHTTPHead {
        guard let headString = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1) else {
            throw RemoteProviderError.connectionFailed("Unable to decode HTTP response headers.")
        }
        let lines = headString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw RemoteProviderError.connectionFailed("Empty HTTP status line.")
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw RemoteProviderError.connectionFailed("Malformed HTTP status line: \(statusLine)")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let contentLength = headers["content-length"].flatMap { Int($0) }
        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") ?? false
        return ParsedHTTPHead(
            statusCode: statusCode,
            headers: headers,
            contentLength: contentLength,
            isChunked: isChunked
        )
    }

    static func decodeChunkedBody(_ data: Data) throws -> Data {
        let (decoded, _, _) = try decodeAvailableChunks(data)
        return decoded
    }

    static func decodeAvailableChunks(_ data: Data) throws -> (decoded: Data, finished: Bool, remainder: Data) {
        let crlf = Data("\r\n".utf8)
        var output = Data()
        var cursor = data.startIndex

        while cursor < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                break
            }
            let sizeSlice = data[cursor..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeSlice, encoding: .ascii) else {
                throw RemoteProviderError.parseError("Invalid HTTP chunk size encoding.")
            }
            let sizeToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkLength = Int(sizeToken, radix: 16), chunkLength >= 0 else {
                throw RemoteProviderError.parseError("Malformed HTTP chunk size: \(sizeLine)")
            }
            if chunkLength == 0 {
                return (output, true, Data())
            }
            let payloadStart = lineEnd.upperBound
            let available = data.distance(from: payloadStart, to: data.endIndex)
            guard available >= chunkLength + 2 else {
                break
            }
            let payloadEnd = data.index(payloadStart, offsetBy: chunkLength)
            output.append(data[payloadStart..<payloadEnd])
            cursor = data.index(payloadEnd, offsetBy: 2)
        }

        let remainder = cursor < data.endIndex ? Data(data[cursor...]) : Data()
        return (output, false, remainder)
    }

    static func buildHTTPRequest(
        method: String,
        host: String,
        port: Int,
        encodedPath: String,
        headers: [String: String],
        body: Data?
    ) -> Data {
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        var lines: [String] = [
            "\(method) \(encodedPath) HTTP/1.1",
            "Host: \(formattedHost):\(port)",
            "User-Agent: OleinPlayer/1.0",
            "Connection: close"
        ]
        for (key, value) in headers {
            lines.append("\(key): \(value)")
        }
        if let body, !body.isEmpty {
            lines.append("Content-Length: \(body.count)")
        }
        var request = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body, !body.isEmpty {
            request.append(body)
        }
        return request
    }

    static func extractOSStatus(from error: NWError?) -> Int32? {
        guard let error else { return nil }
        if case .tls(let status) = error {
            return status
        }
        if case .posix(let code) = error {
            return code.rawValue
        }
        return nil
    }

    static func isLikelyPlainHTTPStatus(_ status: Int32) -> Bool {
        // Common SecureTransport/BoringSSL codes when speaking TLS to a plaintext HTTP port
        let plainHTTPStatuses: Set<Int32> = [-9800, -9806, -9809, -9820, -9843, -9844]
        return plainHTTPStatuses.contains(status)
    }

    // MARK: - Private Connection Plumbing

    private static func makePinnedConnection(
        host: String,
        port: Int,
        profile: ServerProfile,
        tlsTrustPolicy: PerHostTLSTrustPolicy
    ) throws -> (
        NWConnection,
        SendableNWConnection,
        DispatchQueue,
        OSAllocatedUnfairLock<String?>,
        OSAllocatedUnfairLock<RemoteProviderError?>
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw RemoteProviderError.invalidURL("\(host):\(port)")
        }

        let queue = DispatchQueue(label: "com.olien.player.pinned-webdav")
        let certBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        let tlsErrorBox = OSAllocatedUnfairLock<RemoteProviderError?>(initialState: nil)
        let allowSelfSigned = profile.allowSelfSignedForHost
        let pinSelfSigned = profile.pinSelfSignedTLS

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            let presentedSHA: String?
            if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
               let leaf = chain.first {
                let sha = PerHostTLSTrustPolicy.sha256Hex(of: leaf)
                presentedSHA = sha
                certBox.withLock { $0 = sha }
            } else {
                presentedSHA = nil
            }

            if allowSelfSigned {
                if let pinned = try? tlsTrustPolicy.trustedSHA256(forHost: host, port: port),
                   let presentedSHA,
                   pinned != presentedSHA {
                    tlsErrorBox.withLock {
                        $0 = .tlsUntrusted(host: host, port: port, sha256: presentedSHA)
                    }
                    complete(false)
                    return
                }
                complete(true)
                return
            }

            if pinSelfSigned {
                switch tlsTrustPolicy.evaluateServerTrust(trust, forHost: host, port: port) {
                case .trusted:
                    complete(true)
                case .untrusted(_, let sha):
                    tlsErrorBox.withLock {
                        $0 = .tlsUntrusted(host: host, port: port, sha256: sha ?? presentedSHA)
                    }
                    complete(false)
                }
                return
            }

            var cfError: CFError?
            if SecTrustEvaluateWithError(trust, &cfError) {
                complete(true)
            } else {
                tlsErrorBox.withLock {
                    $0 = .tlsUntrusted(host: host, port: port, sha256: presentedSHA)
                }
                complete(false)
            }
        }, queue)

        let parameters = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        return (connection, SendableNWConnection(connection), queue, certBox, tlsErrorBox)
    }

    private static func waitUntilReady(
        connection: NWConnection,
        connBox: SendableNWConnection,
        queue: DispatchQueue,
        timeout: TimeInterval,
        tlsErrorBox: OSAllocatedUnfairLock<RemoteProviderError?>
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let settled = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(_ result: Result<Void, Error>) {
                let shouldResume = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let error):
                    if let tlsError = tlsErrorBox.withLock({ $0 }) {
                        finish(.failure(tlsError))
                    } else if let status = extractOSStatus(from: error) {
                        let hint = isLikelyPlainHTTPStatus(status)
                            ? "（此連接埠可能是 HTTP 而非 HTTPS，請確認 5005/5006 設定）"
                            : ""
                        finish(.failure(RemoteProviderError.connectionFailed("TLS 交握失敗 (OSStatus \(status))：\(error.localizedDescription)\(hint)")))
                    } else {
                        finish(.failure(RemoteProviderError.connectionFailed(error.localizedDescription)))
                    }
                case .cancelled:
                    finish(.failure(RemoteProviderError.cancelled))
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + max(5.0, timeout)) {
                connBox.connection.cancel()
                finish(.failure(RemoteProviderError.timeout))
            }
        }
    }

    private static func sendAll(
        _ data: Data,
        on connBox: SendableNWConnection,
        queue: DispatchQueue,
        timeout: TimeInterval
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let settled = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ result: Result<Void, Error>) {
                let shouldResume = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            connBox.connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    finish(.failure(RemoteProviderError.connectionFailed(error.localizedDescription)))
                } else {
                    finish(.success(()))
                }
            })

            queue.asyncAfter(deadline: .now() + max(5.0, timeout)) {
                finish(.failure(RemoteProviderError.timeout))
            }
        }
    }

    private static func receiveChunk(
        on connBox: SendableNWConnection,
        queue: DispatchQueue,
        timeout: TimeInterval
    ) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data?, Bool), Error>) in
            let settled = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ result: Result<(Data?, Bool), Error>) {
                let shouldResume = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            connBox.connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { content, _, isComplete, error in
                if let error {
                    finish(.failure(RemoteProviderError.connectionFailed(error.localizedDescription)))
                } else {
                    finish(.success((content, isComplete)))
                }
            }

            queue.asyncAfter(deadline: .now() + max(5.0, timeout)) {
                finish(.failure(RemoteProviderError.timeout))
            }
        }
    }

    private static func receiveUntilEOF(
        on connBox: SendableNWConnection,
        queue: DispatchQueue,
        timeout: TimeInterval
    ) async throws -> Data {
        var accumulated = Data()
        while true {
            let (chunk, isComplete) = try await receiveChunk(on: connBox, queue: queue, timeout: timeout)
            if let chunk, !chunk.isEmpty {
                accumulated.append(chunk)
            }
            if isComplete {
                break
            }
        }
        return accumulated
    }
}

private final class SendableNWConnection: @unchecked Sendable {
    let connection: NWConnection
    init(_ connection: NWConnection) { self.connection = connection }
}

import AudioEngine
import Core
import Darwin
import Foundation
import Indexer
import Network
import RemoteProviders

// MARK: - Testable HTTP Protocol Types

/// Supported HTTP methods for `CastLocalStreamProxy`.
public enum CastHTTPMethod: Sendable, Equatable {
    case get
    case head
    case other(String)

    public init(rawValue: String) {
        switch rawValue.uppercased() {
        case "GET": self = .get
        case "HEAD": self = .head
        default: self = .other(rawValue.uppercased())
        }
    }

    public var rawValue: String {
        switch self {
        case .get: return "GET"
        case .head: return "HEAD"
        case .other(let method): return method
        }
    }
}

/// Parsed route for `CastLocalStreamProxy`.
public enum CastProxyRoute: Sendable, Equatable {
    case stream(token: String, trackID: UUID, fileExtension: String)
    case artwork(token: String, albumHash: String)
    case notFound

    /// Extracts the bearer token from the route, if present.
    public var token: String? {
        switch self {
        case .stream(let token, _, _), .artwork(let token, _):
            return token
        case .notFound:
            return nil
        }
    }
}

/// Parsed HTTP/1.1 request received by `CastLocalStreamProxy`.
public struct CastHTTPRequest: Sendable, Equatable {
    public let method: CastHTTPMethod
    public let rawPath: String
    public let headers: [String: String]
    public let route: CastProxyRoute

    public init(
        method: CastHTTPMethod,
        rawPath: String,
        headers: [String: String],
        route: CastProxyRoute
    ) {
        self.method = method
        self.rawPath = rawPath
        self.headers = headers
        self.route = route
    }

    public func headerValue(for name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// Resolved byte range `[start, end]` within a resource of `totalLength`.
public struct CastByteRange: Sendable, Equatable {
    public let start: Int64
    public let end: Int64
    public let totalLength: Int64

    public init(start: Int64, end: Int64, totalLength: Int64) {
        self.start = start
        self.end = end
        self.totalLength = totalLength
    }

    public var contentLength: Int64 {
        max(0, end - start + 1)
    }

    public var contentRangeHeader: String {
        "bytes \(start)-\(end)/\(totalLength)"
    }

    /// Returns the number of bytes to read/write starting at `offset`, clamped to `maxChunkSize` and `end`.
    public func clampedChunkLength(offset: Int64, maxChunkSize: Int) -> Int {
        guard offset <= end, maxChunkSize > 0 else { return 0 }
        let remaining = end - offset + 1
        return Int(min(Int64(maxChunkSize), remaining))
    }
}

/// Health classification for an existing `NWListener` before reusing it on `start()`.
public enum CastListenerHealth: Sendable, Equatable {
    case healthy
    case restartRequired(reason: String)
}

/// Summary of an HTTP byte-range stream transfer for diagnostics and early-termination detection.
public struct CastStreamTransferSummary: Sendable, Equatable {
    public let requestedCount: Int64
    public let bytesSent: Int64
    public let terminationReason: String

    public init(requestedCount: Int64, bytesSent: Int64, terminationReason: String) {
        self.requestedCount = requestedCount
        self.bytesSent = bytesSent
        self.terminationReason = terminationReason
    }

    public var isComplete: Bool {
        bytesSent >= requestedCount
    }
}

/// Result of parsing an HTTP `Range` header against a known resource length.
public enum CastByteRangeResult: Sendable, Equatable {
    case full(totalLength: Int64)
    case partial(CastByteRange)
    case unsatisfiable(totalLength: Int64)
}

/// HTTP/1.1 response header builder.
public struct CastHTTPResponseHeader: Sendable, Equatable {
    public let statusCode: Int
    public let reasonPhrase: String
    public let headers: [(String, String)]

    public init(statusCode: Int, reasonPhrase: String, headers: [(String, String)]) {
        self.statusCode = statusCode
        self.reasonPhrase = reasonPhrase
        self.headers = headers
    }

    public static func == (lhs: CastHTTPResponseHeader, rhs: CastHTTPResponseHeader) -> Bool {
        lhs.statusCode == rhs.statusCode
            && lhs.reasonPhrase == rhs.reasonPhrase
            && lhs.headers.count == rhs.headers.count
            && zip(lhs.headers, rhs.headers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public func headerValue(for name: String) -> String? {
        let target = name.lowercased()
        return headers.first { $0.0.lowercased() == target }?.1
    }

    /// Serializes the status line and headers into CRLF-delimited UTF-8 data.
    public func serialized() -> Data {
        var lines = ["HTTP/1.1 \(statusCode) \(reasonPhrase)"]
        for (key, value) in headers {
            lines.append("\(key): \(value)")
        }
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }
}

/// Parses HTTP/1.1 `Range` headers (`bytes=start-end`, `bytes=start-`, `bytes=-suffix`).
public enum CastByteRangeParser {
    public static func parse(headerValue: String?, totalLength: Int64) -> CastByteRangeResult {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .full(totalLength: max(0, totalLength))
        }

        guard totalLength > 0 else {
            return .unsatisfiable(totalLength: 0)
        }

        let lowercased = raw.lowercased()
        guard lowercased.hasPrefix("bytes=") else {
            return .unsatisfiable(totalLength: totalLength)
        }

        let spec = String(raw.dropFirst("bytes=".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Multi-range requests are not needed by Cast receivers; reject cleanly if comma-separated.
        guard !spec.contains(","), let dashIndex = spec.firstIndex(of: "-") else {
            return .unsatisfiable(totalLength: totalLength)
        }

        let startPart = String(spec[..<dashIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let endPart = String(spec[spec.index(after: dashIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)

        if startPart.isEmpty {
            // Suffix byte range: bytes=-<suffixLength>
            guard let suffixLength = Int64(endPart), suffixLength > 0 else {
                return .unsatisfiable(totalLength: totalLength)
            }
            let clampedSuffix = min(suffixLength, totalLength)
            let start = totalLength - clampedSuffix
            let end = totalLength - 1
            return .partial(CastByteRange(start: start, end: end, totalLength: totalLength))
        }

        guard let start = Int64(startPart), start >= 0, start < totalLength else {
            return .unsatisfiable(totalLength: totalLength)
        }

        if endPart.isEmpty {
            // Open-ended range: bytes=<start>-
            return .partial(CastByteRange(start: start, end: totalLength - 1, totalLength: totalLength))
        }

        guard let requestedEnd = Int64(endPart), requestedEnd >= start else {
            return .unsatisfiable(totalLength: totalLength)
        }

        let clampedEnd = min(requestedEnd, totalLength - 1)
        return .partial(CastByteRange(start: start, end: clampedEnd, totalLength: totalLength))
    }
}

/// Parses raw HTTP/1.1 request bytes into `CastHTTPRequest`.
public enum CastHTTPRequestParser {
    public static func parse(_ data: Data) -> CastHTTPRequest? {
        guard let rawText = String(data: data, encoding: .utf8) else {
            return nil
        }
        let headerSection: String
        if let range = rawText.range(of: "\r\n\r\n") {
            headerSection = String(rawText[..<range.lowerBound])
        } else {
            headerSection = rawText
        }

        let lines = headerSection
            .components(separatedBy: "\r\n")
            .filter { !$0.isEmpty }
        guard let requestLine = lines.first else {
            return nil
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return nil
        }

        let method = CastHTTPMethod(rawValue: String(parts[0]))
        let rawPath = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            let key = line[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: colonIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                headers[key] = value
            }
        }

        let route = parseRoute(path: rawPath)
        return CastHTTPRequest(method: method, rawPath: rawPath, headers: headers, route: route)
    }

    public static func parseRoute(path rawPath: String) -> CastProxyRoute {
        let pathOnly = rawPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawPath
        let segments = pathOnly.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count == 3 else {
            return .notFound
        }

        let kind = segments[0]
        let token = segments[1]
        let leaf = segments[2]

        switch kind {
        case "stream":
            let dotIndex = leaf.lastIndex(of: ".")
            let idString = dotIndex.map { String(leaf[..<$0]) } ?? leaf
            let ext = dotIndex.map { String(leaf[leaf.index(after: $0)...]) } ?? ""
            guard let trackID = UUID(uuidString: idString) else {
                return .notFound
            }
            return .stream(token: token, trackID: trackID, fileExtension: ext.lowercased())

        case "artwork":
            let albumHash: String
            if leaf.lowercased().hasSuffix(".jpg") {
                albumHash = String(leaf.dropLast(4))
            } else if leaf.lowercased().hasSuffix(".jpeg") {
                albumHash = String(leaf.dropLast(5))
            } else {
                return .notFound
            }
            guard !albumHash.isEmpty else {
                return .notFound
            }
            return .artwork(token: token, albumHash: albumHash)

        default:
            return .notFound
        }
    }
}

/// Candidate network interface discovered when selecting a LAN IPv4 address for local streaming.
public struct CastNetworkInterfaceCandidate: Sendable, Equatable {
    public let name: String
    public let ipv4: String
    public let isUp: Bool
    public let isRunning: Bool
    public let isLoopback: Bool

    public init(
        name: String,
        ipv4: String,
        isUp: Bool,
        isRunning: Bool = true,
        isLoopback: Bool = false
    ) {
        self.name = name
        self.ipv4 = ipv4
        self.isUp = isUp
        self.isRunning = isRunning
        self.isLoopback = isLoopback
    }
}

/// Active endpoint details returned when `CastLocalStreamProxy` starts.
public struct CastProxyEndpoint: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    public let sessionToken: String

    public init(host: String, port: UInt16, sessionToken: String) {
        self.host = host
        self.port = port
        self.sessionToken = sessionToken
    }

    public var baseURLString: String {
        "http://\(host):\(port)"
    }
}

/// Errors thrown by `CastLocalStreamProxy`.
public enum CastProxyError: Error, Sendable, Equatable, LocalizedError {
    case wifiInterfaceUnavailable
    case listenerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .wifiInterfaceUnavailable:
            return "Active Wi-Fi (en0) IPv4 interface is unavailable for Chromecast local streaming."
        case .listenerFailed(let detail):
            return "Failed to start local Cast HTTP proxy: \(detail)"
        }
    }
}

// MARK: - CastLocalStreamProxy

/// Embedded HTTP/1.1 Range & Artwork proxy server using `Network.framework` (`NWListener` on an
/// ephemeral port) bound strictly to the active Wi-Fi (`en0`) IPv4 interface.
/// Started only when a Cast session begins and stopped cleanly when the session ends.
public actor CastLocalStreamProxy {
    public static let streamChunkSize = 256 * 1024
    private static let maxHeaderBytes = 16 * 1024
    private static let listenerStartTimeout: DispatchTimeInterval = .seconds(5)
    private static let headerReceiveTimeout: DispatchTimeInterval = .seconds(10)
    private static let gracefulCloseTimeout: DispatchTimeInterval = .seconds(2)
    private static let maxEmptyHeaderReads = 3
    private static let remoteReadRetryDelayNanoseconds: UInt64 = 250_000_000

    private let offlineCacheManager: OfflineCacheManager?
    private let artworkCache: ArtworkCache?
    private let providerResolver: @Sendable (UUID) async -> (any RemoteMediaProvider)?
    private let interfaceAddressProvider: @Sendable () -> String?
    private let networkQueue = DispatchQueue(label: "com.symfonium.castproxy.network", qos: .userInitiated)

    private var listener: NWListener?
    private var pendingStartTask: Task<CastProxyEndpoint, Error>?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var registeredTracks: [UUID: Track] = [:]
    private var currentEndpoint: CastProxyEndpoint?

    public init(
        offlineCacheManager: OfflineCacheManager? = nil,
        artworkCache: ArtworkCache? = nil,
        providerResolver: @escaping @Sendable (UUID) async -> (any RemoteMediaProvider)?,
        interfaceAddressProvider: @escaping @Sendable () -> String? = CastLocalStreamProxy.activeWiFiIPv4Address
    ) {
        self.offlineCacheManager = offlineCacheManager
        self.artworkCache = artworkCache
        self.providerResolver = providerResolver
        self.interfaceAddressProvider = interfaceAddressProvider
    }

    public var isRunning: Bool {
        guard let listener, currentEndpoint != nil else { return false }
        if case .ready = listener.state {
            return true
        }
        return false
    }

    public var endpoint: CastProxyEndpoint? {
        currentEndpoint
    }

    // MARK: - Lifecycle

    /// Evaluates whether an existing listener/endpoint pair can be reused or must be restarted.
    public nonisolated static func listenerHealthStatus(
        hasListener: Bool,
        hasEndpoint: Bool,
        isReady: Bool,
        isFailed: Bool,
        isCancelled: Bool
    ) -> CastListenerHealth {
        guard hasListener, hasEndpoint else {
            return .restartRequired(reason: "not running")
        }
        if isFailed {
            return .restartRequired(reason: "listener failed")
        }
        if isCancelled {
            return .restartRequired(reason: "listener cancelled")
        }
        if !isReady {
            return .restartRequired(reason: "listener not ready")
        }
        return .healthy
    }

    /// Starts the proxy on an ephemeral port bound strictly to the active LAN IPv4 address (preferring `en0` Wi-Fi).
    /// Verifies an existing listener is still `.ready` (restarting cleanly if `.failed`/`.cancelled` after sleep/lock),
    /// coalesces concurrent callers, enforces a startup timeout, and generates a fresh per-session random UUID token.
    @discardableResult
    public func start() async throws -> CastProxyEndpoint {
        if let existing = currentEndpoint, let activeListener = listener {
            let isReady: Bool
            let isFailed: Bool
            let isCancelled: Bool
            switch activeListener.state {
            case .ready:
                isReady = true; isFailed = false; isCancelled = false
            case .failed:
                isReady = false; isFailed = true; isCancelled = false
            case .cancelled:
                isReady = false; isFailed = false; isCancelled = true
            default:
                isReady = false; isFailed = false; isCancelled = false
            }

            switch Self.listenerHealthStatus(
                hasListener: true,
                hasEndpoint: true,
                isReady: isReady,
                isFailed: isFailed,
                isCancelled: isCancelled
            ) {
            case .healthy:
                return existing
            case .restartRequired(let reason):
                AppLogger.shared.warning("CastProxy", "Restarting unhealthy listener (\(reason))")
                resetDeadListener()
            }
        }
        if let pending = pendingStartTask {
            return try await pending.value
        }

        let startTask = Task<CastProxyEndpoint, Error> {
            try await self.performStart()
        }
        pendingStartTask = startTask
        defer { pendingStartTask = nil }

        return try await startTask.value
    }

    private func performStart() async throws -> CastProxyEndpoint {
        let resolvedLAN = Self.activeLANInterface()
        guard let wifiIP = interfaceAddressProvider(), !wifiIP.isEmpty else {
            AppLogger.shared.warning("CastProxy", "No active LAN/Wi-Fi IPv4 interface available for proxy")
            throw CastProxyError.wifiInterfaceUnavailable
        }

        let isLoopbackTestIP = wifiIP.hasPrefix("127.")
        let matchedInterfaceName: String? = (resolvedLAN?.ipv4 == wifiIP) ? resolvedLAN?.name : nil

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if !isLoopbackTestIP {
            parameters.prohibitedInterfaceTypes = [.cellular, .loopback]
            if matchedInterfaceName == nil || matchedInterfaceName == "en0" {
                parameters.requiredInterfaceType = .wifi
            }
        }
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(wifiIP),
            port: .any
        )

        let nwListener: NWListener
        do {
            nwListener = try NWListener(using: parameters)
        } catch {
            AppLogger.shared.error("CastProxy", "Failed to create NWListener on \(wifiIP) (iface=\(matchedInterfaceName ?? "custom")): \(error.localizedDescription)")
            throw CastProxyError.listenerFailed(error.localizedDescription)
        }

        // Cancel any lingering listener before installing the new one.
        if let previous = self.listener {
            previous.stateUpdateHandler = nil
            previous.newConnectionHandler = nil
            previous.cancel()
        }

        let token = UUID().uuidString
        self.listener = nwListener

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let box = OnceContinuationBox()
            let timeoutWork = DispatchWorkItem { [weak self] in
                box.resumeOnce {
                    AppLogger.shared.error("CastProxy", "NWListener timed out waiting for ready on \(wifiIP) (iface=\(matchedInterfaceName ?? "custom"))")
                    nwListener.cancel()
                    continuation.resume(
                        throwing: CastProxyError.listenerFailed("Timed out waiting for listener on \(wifiIP)")
                    )
                    Task { await self?.stop() }
                }
            }
            box.setTimeout(timeoutWork)
            self.networkQueue.asyncAfter(deadline: .now() + Self.listenerStartTimeout, execute: timeoutWork)

            nwListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let port = nwListener.port?.rawValue ?? 0
                    if port > 0 {
                        box.resumeOnce { continuation.resume(returning: port) }
                    } else {
                        box.resumeOnce {
                            continuation.resume(throwing: CastProxyError.listenerFailed("Ephemeral port unavailable"))
                        }
                    }
                case .waiting(let error):
                    AppLogger.shared.warning("CastProxy", "NWListener waiting on \(wifiIP): \(error.localizedDescription)")
                case .failed(let error):
                    AppLogger.shared.error("CastProxy", "NWListener failed on \(wifiIP): \(error.localizedDescription)")
                    box.resumeOnce {
                        continuation.resume(throwing: CastProxyError.listenerFailed(error.localizedDescription))
                    }
                    Task { await self?.handleListenerTerminalState(for: nwListener, description: error.localizedDescription) }
                case .cancelled:
                    box.resumeOnce {
                        continuation.resume(throwing: CastProxyError.listenerFailed("Listener cancelled"))
                    }
                    Task { await self?.handleListenerTerminalState(for: nwListener, description: "cancelled") }
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                Task {
                    await self?.acceptConnection(connection)
                }
            }

            nwListener.start(queue: self.networkQueue)
        }

        let endpoint = CastProxyEndpoint(host: wifiIP, port: boundPort, sessionToken: token)
        self.currentEndpoint = endpoint
        AppLogger.shared.info("CastProxy", "Started on \(endpoint.baseURLString) (iface=\(matchedInterfaceName ?? "custom"))")
        return endpoint
    }

    /// Clears a dead/unhealthy listener and its connections while preserving `registeredTracks`
    /// so queued tracks remain valid if `start()` rebinds after lock/sleep.
    private func resetDeadListener() {
        let cancelledTasks = activeTasks.count
        let cancelledConnections = activeConnections.count

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()

        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()
        currentEndpoint = nil

        if cancelledTasks > 0 || cancelledConnections > 0 {
            AppLogger.shared.info("CastProxy", "Reset dead listener (cancelledConns=\(cancelledConnections), cancelledTasks=\(cancelledTasks))")
        }
    }

    private func handleListenerTerminalState(for target: NWListener, description: String) {
        guard self.listener === target else { return }
        AppLogger.shared.warning("CastProxy", "Active listener terminated (\(description)); clearing for restart on next start()")
        resetDeadListener()
    }

    /// Stops the proxy listener, cancels all active connections & tasks, and clears the session token.
    public func stop() {
        let cancelledTasks = activeTasks.count
        let cancelledConnections = activeConnections.count

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()

        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()
        registeredTracks.removeAll()
        currentEndpoint = nil

        if cancelledTasks > 0 || cancelledConnections > 0 {
            AppLogger.shared.info("CastProxy", "Stopped (cancelledConns=\(cancelledConnections), cancelledTasks=\(cancelledTasks))")
        }
    }

    // MARK: - Track Registration & URL Construction

    public func registerTracks(_ tracks: [Track]) {
        for track in tracks {
            registeredTracks[track.id] = track
        }
    }

    public func streamURL(for track: Track) -> URL? {
        registeredTracks[track.id] = track
        guard let endpoint = currentEndpoint else { return nil }
        let ext = Self.normalizedFileExtension(for: track)
        return URL(string: "\(endpoint.baseURLString)/stream/\(endpoint.sessionToken)/\(track.id.uuidString).\(ext)")
    }

    public func artworkURL(forAlbumHash albumHash: String) -> URL? {
        guard let endpoint = currentEndpoint, !albumHash.isEmpty else { return nil }
        return URL(string: "\(endpoint.baseURLString)/artwork/\(endpoint.sessionToken)/\(albumHash).jpg")
    }

    // MARK: - Pure Testable Helpers

    /// Maps a file extension to an accurate audio/image MIME type for Chromecast.
    public nonisolated static func mimeType(forExtension ext: String) -> String {
        switch ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() {
        case "flac":
            return "audio/flac"
        case "m4a", "m4b", "mp4", "alac", "aac":
            return "audio/mp4"
        case "mp3":
            return "audio/mpeg"
        case "wav":
            return "audio/wav"
        case "ogg", "oga", "opus":
            return "audio/ogg"
        case "webm", "weba":
            return "audio/webm"
        case "aiff", "aif":
            return "audio/aiff"
        case "jpg", "jpeg":
            return "image/jpeg"
        default:
            return "application/octet-stream"
        }
    }

    /// Validates a request's bearer token against the active session token.
    public nonisolated static func validateToken(_ token: String?, expectedToken: String?) -> Bool {
        guard let token, !token.isEmpty,
              let expectedToken, !expectedToken.isEmpty else {
            return false
        }
        return token == expectedToken
    }

    /// Builds a `403 Forbidden` HTTP/1.1 response header.
    public nonisolated static func buildForbiddenResponseHeader() -> CastHTTPResponseHeader {
        CastHTTPResponseHeader(
            statusCode: 403,
            reasonPhrase: "Forbidden",
            headers: [
                ("Content-Length", "0"),
                ("Connection", "close")
            ]
        )
    }

    /// Builds a `404 Not Found` HTTP/1.1 response header.
    public nonisolated static func buildNotFoundResponseHeader() -> CastHTTPResponseHeader {
        CastHTTPResponseHeader(
            statusCode: 404,
            reasonPhrase: "Not Found",
            headers: [
                ("Content-Length", "0"),
                ("Connection", "close")
            ]
        )
    }

    /// Builds a `405 Method Not Allowed` HTTP/1.1 response header.
    public nonisolated static func buildMethodNotAllowedResponseHeader() -> CastHTTPResponseHeader {
        CastHTTPResponseHeader(
            statusCode: 405,
            reasonPhrase: "Method Not Allowed",
            headers: [
                ("Allow", "GET, HEAD"),
                ("Content-Length", "0"),
                ("Connection", "close")
            ]
        )
    }

    /// Builds an HTTP/1.1 response header (`200`, `206`, `405`, or `416`) for a media stream request.
    public nonisolated static func buildStreamResponseHeader(
        method: CastHTTPMethod,
        rangeHeader: String?,
        totalLength: Int64,
        mimeType: String
    ) -> (header: CastHTTPResponseHeader, byteRange: CastByteRange?) {
        guard method == .get || method == .head else {
            return (buildMethodNotAllowedResponseHeader(), nil)
        }

        switch CastByteRangeParser.parse(headerValue: rangeHeader, totalLength: totalLength) {
        case .full(let length):
            let header = CastHTTPResponseHeader(
                statusCode: 200,
                reasonPhrase: "OK",
                headers: [
                    ("Content-Type", mimeType),
                    ("Content-Length", "\(length)"),
                    ("Accept-Ranges", "bytes"),
                    ("Access-Control-Allow-Origin", "*"),
                    ("Connection", "close")
                ]
            )
            let range = length > 0 ? CastByteRange(start: 0, end: length - 1, totalLength: length) : nil
            return (header, range)

        case .partial(let byteRange):
            let header = CastHTTPResponseHeader(
                statusCode: 206,
                reasonPhrase: "Partial Content",
                headers: [
                    ("Content-Type", mimeType),
                    ("Content-Length", "\(byteRange.contentLength)"),
                    ("Content-Range", byteRange.contentRangeHeader),
                    ("Accept-Ranges", "bytes"),
                    ("Access-Control-Allow-Origin", "*"),
                    ("Connection", "close")
                ]
            )
            return (header, byteRange)

        case .unsatisfiable(let length):
            let header = CastHTTPResponseHeader(
                statusCode: 416,
                reasonPhrase: "Range Not Satisfiable",
                headers: [
                    ("Content-Range", "bytes */\(length)"),
                    ("Content-Length", "0"),
                    ("Connection", "close")
                ]
            )
            return (header, nil)
        }
    }

    /// Returns `true` if `ip` is a valid IPv4 address suitable for LAN binding
    /// (excludes `0.0.0.0/8`, loopback `127.0.0.0/8`, link-local `169.254.0.0/16`, and multicast/reserved `>=224`).
    public nonisolated static func isRoutableLANIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, let value = UInt8(part) else { return false }
            octets.append(value)
        }
        if octets[0] == 0 || octets[0] == 127 || octets[0] >= 224 {
            return false
        }
        if octets[0] == 169 && octets[1] == 254 {
            return false
        }
        return true
    }

    /// Returns `true` if `ip` is an RFC1918 private LAN IPv4 address (`10/8`, `172.16/12`, `192.168/16`).
    public nonisolated static func isPrivateLANIPv4(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        guard let o0 = UInt8(parts[0]),
              let o1 = UInt8(parts[1]),
              UInt8(parts[2]) != nil,
              UInt8(parts[3]) != nil else {
            return false
        }
        if o0 == 10 { return true }
        if o0 == 172 && (16...31).contains(o1) { return true }
        if o0 == 192 && o1 == 168 { return true }
        return false
    }

    /// Selects the best LAN IPv4 interface from discovered candidates.
    /// Priority: `en0` private IPv4 > `en0` routable IPv4 > other `en*` private IPv4 > other `en*` routable IPv4.
    /// Rejects down/non-running/loopback/VPN/cellular/link-local/unspecified candidates.
    public nonisolated static func selectBestLANInterface(
        from candidates: [CastNetworkInterfaceCandidate]
    ) -> CastNetworkInterfaceCandidate? {
        let eligible = candidates.filter { candidate in
            candidate.isUp
                && candidate.isRunning
                && !candidate.isLoopback
                && candidate.name.hasPrefix("en")
                && isRoutableLANIPv4(candidate.ipv4)
        }
        if let en0Private = eligible.first(where: { $0.name == "en0" && isPrivateLANIPv4($0.ipv4) }) {
            return en0Private
        }
        if let en0Any = eligible.first(where: { $0.name == "en0" }) {
            return en0Any
        }
        if let otherPrivate = eligible.first(where: { isPrivateLANIPv4($0.ipv4) }) {
            return otherPrivate
        }
        return eligible.first
    }

    /// Returns the best active LAN IPv4 interface (preferring Wi-Fi `en0`).
    public nonisolated static func activeLANInterface() -> CastNetworkInterfaceCandidate? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return nil
        }
        defer { freeifaddrs(ifaddrPointer) }

        var candidates: [CastNetworkInterfaceCandidate] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result == 0 {
                    let ip = String(cString: hostname)
                    if !ip.isEmpty {
                        candidates.append(
                            CastNetworkInterfaceCandidate(
                                name: name,
                                ipv4: ip,
                                isUp: isUp,
                                isRunning: isRunning,
                                isLoopback: isLoopback
                            )
                        )
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return selectBestLANInterface(from: candidates)
    }

    /// Returns the active Wi-Fi (`en0`) / LAN IPv4 address on iOS, or `nil` if unavailable.
    public nonisolated static func activeWiFiIPv4Address() -> String? {
        activeLANInterface()?.ipv4
    }

    // MARK: - Connection Handling

    private func acceptConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                Task { await self?.removeConnection(key: key) }
            default:
                break
            }
        }
        connection.start(queue: networkQueue)

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.processConnection(connection, key: key)
        }
        activeTasks[key] = task
    }

    private func removeConnection(key: ObjectIdentifier) {
        activeConnections.removeValue(forKey: key)
        activeTasks.removeValue(forKey: key)
    }

    private func processConnection(_ connection: NWConnection, key: ObjectIdentifier) async {
        var shouldGracefulClose = false
        defer {
            activeTasks.removeValue(forKey: key)
            activeConnections.removeValue(forKey: key)
            if !shouldGracefulClose {
                connection.cancel()
            }
        }

        guard let requestData = await receiveHTTPHeader(from: connection),
              let request = CastHTTPRequestParser.parse(requestData) else {
            return
        }

        guard request.method == .get || request.method == .head else {
            AppLogger.shared.warning("CastProxy", "Rejected method \(request.method.rawValue)")
            shouldGracefulClose = await sendData(Self.buildMethodNotAllowedResponseHeader().serialized(), on: connection)
            if shouldGracefulClose {
                await finishConnection(connection)
                connection.cancel()
            }
            return
        }

        // Enforce per-session token on every route.
        guard Self.validateToken(request.route.token, expectedToken: currentEndpoint?.sessionToken) else {
            AppLogger.shared.warning("CastProxy", "Rejected unauthorized \(request.method.rawValue) request (403)")
            shouldGracefulClose = await sendData(Self.buildForbiddenResponseHeader().serialized(), on: connection)
            if shouldGracefulClose {
                await finishConnection(connection)
                connection.cancel()
            }
            return
        }

        switch request.route {
        case .stream(_, let trackID, let fileExtension):
            shouldGracefulClose = await handleStreamRequest(request, trackID: trackID, fileExtension: fileExtension, on: connection)
        case .artwork(_, let albumHash):
            shouldGracefulClose = await handleArtworkRequest(request, albumHash: albumHash, on: connection)
        case .notFound:
            AppLogger.shared.warning("CastProxy", "Route not found for \(request.method.rawValue)")
            shouldGracefulClose = await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
        }

        if shouldGracefulClose && !Task.isCancelled {
            await finishConnection(connection)
        }
        connection.cancel()
    }

    @discardableResult
    private func handleStreamRequest(
        _ request: CastHTTPRequest,
        trackID: UUID,
        fileExtension: String,
        on connection: NWConnection
    ) async -> Bool {
        guard let track = registeredTracks[trackID] else {
            AppLogger.shared.warning("CastProxy", "Stream track not registered (404)")
            return await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
        }

        let rangeHeader = request.headerValue(for: "range")
        let effectiveExt = fileExtension.isEmpty ? Self.normalizedFileExtension(for: track) : fileExtension
        let mimeType = Self.mimeType(forExtension: effectiveExt)

        // 1. Check OfflineCacheManager first (open handle BEFORE sending headers to prevent truncated 200/206).
        if let cachedURL = await offlineCacheManager?.cachedFileURL(for: track),
           let totalLength = localFileSize(at: cachedURL) {
            if let handle = try? FileHandle(forReadingFrom: cachedURL) {
                let (header, byteRange) = Self.buildStreamResponseHeader(
                    method: request.method,
                    rangeHeader: rangeHeader,
                    totalLength: totalLength,
                    mimeType: mimeType
                )
                AppLogger.shared.info(
                    "CastProxy",
                    "\(request.method.rawValue) stream [local] ext=\(effectiveExt) range=\(rangeHeader ?? "full") -> \(header.statusCode) total=\(totalLength)"
                )
                let headerSent = await sendData(header.serialized(), on: connection)
                if headerSent && request.method == .get, let byteRange, totalLength > 0 {
                    let summary = await streamLocalFile(handle: handle, range: byteRange, on: connection)
                    if !summary.isComplete {
                        AppLogger.shared.warning(
                            "CastProxy",
                            "Stream ended early [local] ext=\(effectiveExt) sent=\(summary.bytesSent)/\(summary.requestedCount) reason=\(summary.terminationReason)"
                        )
                    }
                    return summary.terminationReason != "clientDisconnected" && summary.terminationReason != "cancelled"
                } else {
                    try? handle.close()
                }
                return headerSent
            } else {
                AppLogger.shared.warning("CastProxy", "Failed to open cached file for ext=\(effectiveExt); falling back to remote")
            }
        }

        // 2. Fall back to RemoteMediaProvider.readRange.
        guard let provider = await providerResolver(track.serverID) else {
            AppLogger.shared.warning("CastProxy", "No provider for stream track (404)")
            return await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
        }

        var totalLength = track.fileSize
        if totalLength <= 0 {
            if let statEntry = try? await provider.stat(path: track.filePath),
               let statSize = statEntry.size {
                totalLength = statSize
            }
        }

        guard totalLength > 0 else {
            AppLogger.shared.warning("CastProxy", "Unknown stream length for ext=\(effectiveExt) (404)")
            return await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
        }

        let (header, byteRange) = Self.buildStreamResponseHeader(
            method: request.method,
            rangeHeader: rangeHeader,
            totalLength: totalLength,
            mimeType: mimeType
        )
        AppLogger.shared.info(
            "CastProxy",
            "\(request.method.rawValue) stream [remote] ext=\(effectiveExt) range=\(rangeHeader ?? "full") -> \(header.statusCode) total=\(totalLength)"
        )
        let headerSent = await sendData(header.serialized(), on: connection)

        if headerSent && request.method == .get, let byteRange {
            let summary = await streamRemoteFile(provider: provider, path: track.filePath, range: byteRange, on: connection)
            if !summary.isComplete {
                AppLogger.shared.warning(
                    "CastProxy",
                    "Stream ended early [remote] ext=\(effectiveExt) sent=\(summary.bytesSent)/\(summary.requestedCount) reason=\(summary.terminationReason)"
                )
            }
            return summary.terminationReason != "clientDisconnected" && summary.terminationReason != "cancelled"
        }
        return headerSent
    }

    @discardableResult
    private func handleArtworkRequest(
        _ request: CastHTTPRequest,
        albumHash: String,
        on connection: NWConnection
    ) async -> Bool {
        guard let artworkCache else {
            return await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
        }

        var url = await artworkCache.cachedArtworkURL(albumHash: albumHash, size: .nowPlaying1000)
        if url == nil {
            url = await artworkCache.cachedArtworkURL(albumHash: albumHash, size: .grid300)
        }

        guard let artworkURL = url,
              let imageData = try? Data(contentsOf: artworkURL) else {
            return await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
        }

        let header = CastHTTPResponseHeader(
            statusCode: 200,
            reasonPhrase: "OK",
            headers: [
                ("Content-Type", "image/jpeg"),
                ("Content-Length", "\(imageData.count)"),
                ("Cache-Control", "public, max-age=3600"),
                ("Access-Control-Allow-Origin", "*"),
                ("Connection", "close")
            ]
        )
        let headerSent = await sendData(header.serialized(), on: connection)

        if headerSent && request.method == .get {
            await sendData(imageData, on: connection)
        }
        return headerSent
    }

    private func streamLocalFile(handle: FileHandle, range: CastByteRange, on connection: NWConnection) async -> CastStreamTransferSummary {
        defer { try? handle.close() }

        let requestedCount = range.contentLength
        var bytesSent: Int64 = 0
        var offset = range.start
        var reason = "completed"

        while offset <= range.end {
            if Task.isCancelled {
                reason = "cancelled"
                break
            }
            let chunkCount = range.clampedChunkLength(offset: offset, maxChunkSize: Self.streamChunkSize)
            guard chunkCount > 0 else { break }
            do {
                try handle.seek(toOffset: UInt64(offset))
                guard let chunk = try handle.read(upToCount: chunkCount), !chunk.isEmpty else {
                    reason = "emptyRead"
                    break
                }
                let payload = chunk.count > chunkCount ? Data(chunk.prefix(chunkCount)) : chunk
                let sent = await sendData(payload, on: connection)
                if !sent {
                    reason = Task.isCancelled ? "cancelled" : "clientDisconnected"
                    break
                }
                let count = Int64(payload.count)
                bytesSent += count
                offset += count
            } catch {
                AppLogger.shared.warning("CastProxy", "Local stream read failed at offset=\(offset): \(error.localizedDescription)")
                reason = "readError"
                break
            }
        }
        return CastStreamTransferSummary(
            requestedCount: requestedCount,
            bytesSent: bytesSent,
            terminationReason: reason
        )
    }

    private func streamRemoteFile(
        provider: any RemoteMediaProvider,
        path: String,
        range: CastByteRange,
        on connection: NWConnection
    ) async -> CastStreamTransferSummary {
        let requestedCount = range.contentLength
        var bytesSent: Int64 = 0
        var offset = range.start
        var retriedCurrentOffset = false
        var reason = "completed"

        while offset <= range.end {
            if Task.isCancelled {
                reason = "cancelled"
                break
            }
            let chunkCount = range.clampedChunkLength(offset: offset, maxChunkSize: Self.streamChunkSize)
            guard chunkCount > 0 else { break }
            do {
                let chunk = try await provider.readRange(path: path, offset: offset, length: chunkCount)
                if chunk.isEmpty {
                    reason = "emptyRead"
                    break
                }
                let payload = chunk.count > chunkCount ? Data(chunk.prefix(chunkCount)) : chunk
                let sent = await sendData(payload, on: connection)
                if !sent {
                    reason = Task.isCancelled ? "cancelled" : "clientDisconnected"
                    break
                }
                let count = Int64(payload.count)
                bytesSent += count
                offset += count
                retriedCurrentOffset = false
            } catch {
                if !retriedCurrentOffset && !Task.isCancelled {
                    retriedCurrentOffset = true
                    AppLogger.shared.warning("CastProxy", "Remote read failed at offset=\(offset), retrying once: \(error.localizedDescription)")
                    try? await Task.sleep(nanoseconds: Self.remoteReadRetryDelayNanoseconds)
                    continue
                }
                AppLogger.shared.warning("CastProxy", "Remote stream aborted at offset=\(offset): \(error.localizedDescription)")
                reason = Task.isCancelled ? "cancelled" : "readError"
                break
            }
        }
        return CastStreamTransferSummary(
            requestedCount: requestedCount,
            bytesSent: bytesSent,
            terminationReason: reason
        )
    }

    private func receiveHTTPHeader(from connection: NWConnection) async -> Data? {
        var accumulated = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        var emptyReads = 0

        while accumulated.count < Self.maxHeaderBytes && !Task.isCancelled {
            let chunk: Data? = await withCheckedContinuation { continuation in
                let box = OnceContinuationBox()
                let timeoutWork = DispatchWorkItem {
                    box.resumeOnce {
                        continuation.resume(returning: nil)
                    }
                }
                box.setTimeout(timeoutWork)
                self.networkQueue.asyncAfter(deadline: .now() + Self.headerReceiveTimeout, execute: timeoutWork)

                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        box.resumeOnce { continuation.resume(returning: data) }
                    } else if isComplete || error != nil {
                        box.resumeOnce { continuation.resume(returning: nil) }
                    } else {
                        box.resumeOnce { continuation.resume(returning: Data()) }
                    }
                }
            }

            guard let chunk else {
                return accumulated.isEmpty ? nil : accumulated
            }
            if !chunk.isEmpty {
                emptyReads = 0
                accumulated.append(chunk)
                if accumulated.range(of: delimiter) != nil {
                    return accumulated
                }
            } else {
                emptyReads += 1
                if emptyReads >= Self.maxEmptyHeaderReads {
                    return accumulated.isEmpty ? nil : accumulated
                }
                await Task.yield()
            }
        }
        return accumulated.isEmpty ? nil : accumulated
    }

    private func finishConnection(_ connection: NWConnection) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let box = OnceContinuationBox()
            let timeoutWork = DispatchWorkItem {
                box.resumeOnce {
                    continuation.resume()
                }
            }
            box.setTimeout(timeoutWork)
            self.networkQueue.asyncAfter(deadline: .now() + Self.gracefulCloseTimeout, execute: timeoutWork)

            connection.send(
                content: nil,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in
                    box.resumeOnce {
                        continuation.resume()
                    }
                }
            )
        }
    }

    @discardableResult
    private func sendData(_ data: Data, on connection: NWConnection) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    private func localFileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return nil
        }
        return Int64(size)
    }

    private nonisolated static func normalizedFileExtension(for track: Track) -> String {
        let pathExt = URL(fileURLWithPath: track.filePath).pathExtension.lowercased()
        if !pathExt.isEmpty {
            return pathExt
        }
        let format = track.audioFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return format.isEmpty ? "flac" : format
    }
}

/// Thread-safe one-shot guard ensuring a `CheckedContinuation` is resumed at most once,
/// while cancelling any associated timeout `DispatchWorkItem` without capturing it in `@Sendable` closures.
private final class OnceContinuationBox: @unchecked Sendable {
    private var resumed = false
    private var timeoutWork: DispatchWorkItem?
    private let lock = NSLock()

    func setTimeout(_ work: DispatchWorkItem) {
        lock.lock()
        let shouldCancelImmediately = resumed
        if !shouldCancelImmediately {
            timeoutWork = work
        }
        lock.unlock()

        if shouldCancelImmediately {
            work.cancel()
        }
    }

    func resumeOnce(_ block: () -> Void) {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        let workToCancel = timeoutWork
        timeoutWork = nil
        lock.unlock()

        workToCancel?.cancel()
        block()
    }
}

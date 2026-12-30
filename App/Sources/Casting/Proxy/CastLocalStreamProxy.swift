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

    private let offlineCacheManager: OfflineCacheManager?
    private let artworkCache: ArtworkCache?
    private let providerResolver: @Sendable (UUID) async -> (any RemoteMediaProvider)?
    private let interfaceAddressProvider: @Sendable () -> String?
    private let networkQueue = DispatchQueue(label: "com.symfonium.castproxy.network", qos: .userInitiated)

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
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
        listener != nil && currentEndpoint != nil
    }

    public var endpoint: CastProxyEndpoint? {
        currentEndpoint
    }

    // MARK: - Lifecycle

    /// Starts the proxy on an ephemeral port bound strictly to the active Wi-Fi IPv4 address (`en0`).
    /// Generates a fresh per-session random UUID token.
    @discardableResult
    public func start() async throws -> CastProxyEndpoint {
        if let existing = currentEndpoint, listener != nil {
            return existing
        }

        guard let wifiIP = interfaceAddressProvider(), !wifiIP.isEmpty else {
            throw CastProxyError.wifiInterfaceUnavailable
        }

        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .wifi
        parameters.prohibitedInterfaceTypes = [.cellular, .loopback]
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(wifiIP),
            port: .any
        )

        let nwListener: NWListener
        do {
            nwListener = try NWListener(using: parameters)
        } catch {
            throw CastProxyError.listenerFailed(error.localizedDescription)
        }

        let token = UUID().uuidString
        self.listener = nwListener

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            final class ResumeBox: @unchecked Sendable {
                private var resumed = false
                private let lock = NSLock()
                func resumeOnce(_ block: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    block()
                }
            }
            let box = ResumeBox()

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
                case .failed(let error):
                    box.resumeOnce {
                        continuation.resume(throwing: CastProxyError.listenerFailed(error.localizedDescription))
                    }
                    Task { await self?.stop() }
                case .cancelled:
                    box.resumeOnce {
                        continuation.resume(throwing: CastProxyError.listenerFailed("Listener cancelled"))
                    }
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
        return endpoint
    }

    /// Stops the proxy listener, cancels all active connections, and clears the session token.
    public func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        for connection in activeConnections.values {
            connection.cancel()
        }
        activeConnections.removeAll()
        registeredTracks.removeAll()
        currentEndpoint = nil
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
        case "m4a", "mp4", "alac", "aac":
            return "audio/mp4"
        case "mp3":
            return "audio/mpeg"
        case "wav":
            return "audio/wav"
        case "ogg", "oga", "opus":
            return "audio/ogg"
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
                    ("Connection", "close")
                ]
            )
            return (header, CastByteRange(start: 0, end: max(0, length - 1), totalLength: length))

        case .partial(let byteRange):
            let header = CastHTTPResponseHeader(
                statusCode: 206,
                reasonPhrase: "Partial Content",
                headers: [
                    ("Content-Type", mimeType),
                    ("Content-Length", "\(byteRange.contentLength)"),
                    ("Content-Range", byteRange.contentRangeHeader),
                    ("Accept-Ranges", "bytes"),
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

    /// Returns the active Wi-Fi (`en0`) IPv4 address on iOS, or `nil` if unavailable.
    public nonisolated static func activeWiFiIPv4Address() -> String? {
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return nil
        }
        defer { freeifaddrs(ifaddrPointer) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp, !isLoopback,
               let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" {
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
                            return ip
                        }
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return nil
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

        Task {
            await processConnection(connection, key: key)
        }
    }

    private func removeConnection(key: ObjectIdentifier) {
        activeConnections.removeValue(forKey: key)
    }

    private func processConnection(_ connection: NWConnection, key: ObjectIdentifier) async {
        defer {
            connection.cancel()
            activeConnections.removeValue(forKey: key)
        }

        guard let requestData = await receiveHTTPHeader(from: connection),
              let request = CastHTTPRequestParser.parse(requestData) else {
            return
        }

        guard request.method == .get || request.method == .head else {
            await sendData(Self.buildMethodNotAllowedResponseHeader().serialized(), on: connection)
            return
        }

        // Enforce per-session token on every route.
        guard Self.validateToken(request.route.token, expectedToken: currentEndpoint?.sessionToken) else {
            await sendData(Self.buildForbiddenResponseHeader().serialized(), on: connection)
            return
        }

        switch request.route {
        case .stream(_, let trackID, let fileExtension):
            await handleStreamRequest(request, trackID: trackID, fileExtension: fileExtension, on: connection)
        case .artwork(_, let albumHash):
            await handleArtworkRequest(request, albumHash: albumHash, on: connection)
        case .notFound:
            await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
        }
    }

    private func handleStreamRequest(
        _ request: CastHTTPRequest,
        trackID: UUID,
        fileExtension: String,
        on connection: NWConnection
    ) async {
        guard let track = registeredTracks[trackID] else {
            await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
            return
        }

        let mimeType = Self.mimeType(forExtension: fileExtension.isEmpty ? Self.normalizedFileExtension(for: track) : fileExtension)

        // 1. Check OfflineCacheManager first.
        if let cachedURL = await offlineCacheManager?.cachedFileURL(for: track),
           let totalLength = localFileSize(at: cachedURL) {
            let (header, byteRange) = Self.buildStreamResponseHeader(
                method: request.method,
                rangeHeader: request.headerValue(for: "range"),
                totalLength: totalLength,
                mimeType: mimeType
            )
            await sendData(header.serialized(), on: connection)

            if request.method == .get, let byteRange, totalLength > 0 {
                await streamLocalFile(at: cachedURL, range: byteRange, on: connection)
            }
            return
        }

        // 2. Fall back to RemoteMediaProvider.readRange.
        guard let provider = await providerResolver(track.serverID) else {
            await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
            return
        }

        var totalLength = track.fileSize
        if totalLength <= 0 {
            if let statEntry = try? await provider.stat(path: track.filePath),
               let statSize = statEntry.size {
                totalLength = statSize
            }
        }

        guard totalLength > 0 else {
            await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
            return
        }

        let (header, byteRange) = Self.buildStreamResponseHeader(
            method: request.method,
            rangeHeader: request.headerValue(for: "range"),
            totalLength: totalLength,
            mimeType: mimeType
        )
        await sendData(header.serialized(), on: connection)

        if request.method == .get, let byteRange {
            await streamRemoteFile(provider: provider, path: track.filePath, range: byteRange, on: connection)
        }
    }

    private func handleArtworkRequest(
        _ request: CastHTTPRequest,
        albumHash: String,
        on connection: NWConnection
    ) async {
        guard let artworkCache else {
            await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
            return
        }

        var url = await artworkCache.cachedArtworkURL(albumHash: albumHash, size: .nowPlaying1000)
        if url == nil {
            url = await artworkCache.cachedArtworkURL(albumHash: albumHash, size: .grid300)
        }

        guard let artworkURL = url,
              let imageData = try? Data(contentsOf: artworkURL) else {
            await sendData(Self.buildNotFoundResponseHeader().serialized(), on: connection)
            return
        }

        let header = CastHTTPResponseHeader(
            statusCode: 200,
            reasonPhrase: "OK",
            headers: [
                ("Content-Type", "image/jpeg"),
                ("Content-Length", "\(imageData.count)"),
                ("Cache-Control", "public, max-age=3600"),
                ("Connection", "close")
            ]
        )
        await sendData(header.serialized(), on: connection)

        if request.method == .get {
            await sendData(imageData, on: connection)
        }
    }

    private func streamLocalFile(at url: URL, range: CastByteRange, on connection: NWConnection) async {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }

        var offset = range.start
        let end = range.end
        while offset <= end && !Task.isCancelled {
            let remaining = end - offset + 1
            let chunkCount = Int(min(Int64(Self.streamChunkSize), remaining))
            do {
                try handle.seek(toOffset: UInt64(offset))
                guard let chunk = try handle.read(upToCount: chunkCount), !chunk.isEmpty else {
                    break
                }
                let sent = await sendData(chunk, on: connection)
                if !sent { break }
                offset += Int64(chunk.count)
            } catch {
                break
            }
        }
    }

    private func streamRemoteFile(
        provider: any RemoteMediaProvider,
        path: String,
        range: CastByteRange,
        on connection: NWConnection
    ) async {
        var offset = range.start
        let end = range.end
        while offset <= end && !Task.isCancelled {
            let remaining = end - offset + 1
            let chunkCount = Int(min(Int64(Self.streamChunkSize), remaining))
            do {
                let chunk = try await provider.readRange(path: path, offset: offset, length: chunkCount)
                if chunk.isEmpty { break }
                let sent = await sendData(chunk, on: connection)
                if !sent { break }
                offset += Int64(chunk.count)
            } catch {
                break
            }
        }
    }

    private func receiveHTTPHeader(from connection: NWConnection) async -> Data? {
        var accumulated = Data()
        let delimiter = Data("\r\n\r\n".utf8)

        while accumulated.count < Self.maxHeaderBytes {
            let chunk: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete || error != nil {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }

            guard let chunk else {
                return accumulated.isEmpty ? nil : accumulated
            }
            if !chunk.isEmpty {
                accumulated.append(chunk)
                if accumulated.range(of: delimiter) != nil {
                    return accumulated
                }
            }
        }
        return accumulated
    }

    @discardableResult
    private func sendData(_ data: Data, on connection: NWConnection) async -> Bool {
        await withCheckedContinuation { continuation in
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

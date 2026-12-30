import Core
import Foundation
import Network
import os

// MARK: - FTP Protocol Types & Transport Abstractions

/// Parsed FTP server reply (`<code> <message>`).
public struct FTPReply: Sendable, Equatable {
    public let code: Int
    public let message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }

    public var isPositivePreliminary: Bool { (100...199).contains(code) }
    public var isPositiveCompletion: Bool { (200...299).contains(code) }
    public var isPositiveIntermediate: Bool { (300...399).contains(code) }
}

/// Abstraction over an open FTP passive data connection.
public protocol FTPDataChannel: Sendable {
    func readChunk(maxLength: Int) async throws -> Data?
    func readAll(maxBytes: Int?) async throws -> Data
    func close() async
}

/// Abstraction over an FTP control + passive data session for testability.
public protocol FTPClientSession: Sendable {
    func connect(host: String, port: Int, useTLS: Bool, timeout: TimeInterval) async throws -> FTPReply
    func sendCommand(_ command: String, timeout: TimeInterval) async throws -> FTPReply
    func upgradeControlToTLS(timeout: TimeInterval) async throws
    func openDataChannel(host: String, port: Int, useTLS: Bool, timeout: TimeInterval) async throws -> any FTPDataChannel
    func readReply(timeout: TimeInterval) async throws -> FTPReply
    func close() async
}

/// Factory creating an `FTPClientSession`.
public typealias FTPClientSessionFactory = @Sendable () -> any FTPClientSession

// MARK: - FTP Listing Parser (MLSD & Unix LIST)

/// Parses FTP `MLSD` (RFC 3659) and Unix `LIST` directory entries, including CJK UTF-8 filenames,
/// as well as `PASV` / `EPSV` passive endpoint responses.
public enum FTPListingParser {
    /// Synology DSM default passive FTP data port range (`55536–55567`).
    public static let synologyDefaultPassivePortRange: ClosedRange<Int> = 55536...55567

    private static let mlsdSecondFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter
    }()

    private static let mlsdFractionFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss.SSS"
        return formatter
    }()

    /// Parses a full `MLSD` response body into `RemoteFileEntry` items, skipping `.` / `..` and `ignoredPatterns`.
    public static func parseMLSDResponse(
        _ response: String,
        basePath: String,
        ignoredPatterns: [String] = []
    ) -> [RemoteFileEntry] {
        response
            .components(separatedBy: .newlines)
            .compactMap { parseMLSDLine($0, basePath: basePath) }
            .filter { !RemotePathUtilities.isIgnored(name: $0.name, patterns: ignoredPatterns) }
    }

    /// Parses a single RFC 3659 `MLSD` line (e.g. `type=file;size=1024;modify=20250315143022;track.flac`).
    public static func parseMLSDLine(_ rawLine: String, basePath: String) -> RemoteFileEntry? {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        guard !line.isEmpty else { return nil }

        // RFC 3659: facts-list SP pathname
        guard let spaceIndex = line.firstIndex(of: " ") else { return nil }
        let factsPart = String(line[..<spaceIndex])
        let namePart = String(line[line.index(after: spaceIndex)...])
        guard !namePart.isEmpty, namePart != ".", namePart != ".." else {
            return nil
        }

        var isDirectory = false
        var shouldSkip = false
        var size: Int64?
        var modifiedAt: Date?

        for fact in factsPart.split(separator: ";", omittingEmptySubsequences: true) {
            let pair = fact.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = pair[0].lowercased()
            let value = String(pair[1])

            switch key {
            case "type":
                let lowerType = value.lowercased()
                if lowerType == "cdir" || lowerType == "pdir" {
                    shouldSkip = true
                } else if lowerType == "dir" {
                    isDirectory = true
                } else if lowerType == "file" {
                    isDirectory = false
                }
            case "size":
                size = Int64(value)
            case "modify":
                modifiedAt = parseMLSDDate(value)
            default:
                break
            }
        }

        if shouldSkip {
            return nil
        }

        let fullPath = RemotePathUtilities.joinPath(basePath, namePart)
        return RemoteFileEntry(
            name: namePart,
            path: fullPath,
            isDirectory: isDirectory,
            size: isDirectory ? nil : size,
            modifiedAt: modifiedAt
        )
    }

    /// Parses a full Unix `LIST` response body into `RemoteFileEntry` items, skipping `total`, `.` / `..`, and `ignoredPatterns`.
    public static func parseUnixListResponse(
        _ response: String,
        basePath: String,
        ignoredPatterns: [String] = [],
        referenceDate: Date = Date()
    ) -> [RemoteFileEntry] {
        response
            .components(separatedBy: .newlines)
            .compactMap { parseUnixListLine($0, basePath: basePath, referenceDate: referenceDate) }
            .filter { !RemotePathUtilities.isIgnored(name: $0.name, patterns: ignoredPatterns) }
    }

    /// Parses a single Unix `LIST` line (e.g. `-rw-r--r-- 1 admin users 34567890 Mar 15 14:30 周杰倫 - 七里香.flac`).
    public static func parseUnixListLine(
        _ rawLine: String,
        basePath: String,
        referenceDate: Date = Date()
    ) -> RemoteFileEntry? {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        guard !line.isEmpty else { return nil }
        if line.lowercased().hasPrefix("total ") {
            return nil
        }

        guard let firstChar = line.first,
              firstChar == "-" || firstChar == "d" || firstChar == "l" else {
            return nil
        }

        let isDirectory = (firstChar == "d")
        let isSymlink = (firstChar == "l")

        // Walk 8 whitespace-separated columns: perms, links, owner, group, size, month, day, timeOrYear
        // Then the remainder of the line (preserving spaces and CJK) is the filename.
        var index = line.startIndex
        var tokens: [String] = []
        tokens.reserveCapacity(8)

        while tokens.count < 8, index < line.endIndex {
            while index < line.endIndex, line[index] == " " || line[index] == "\t" {
                index = line.index(after: index)
            }
            guard index < line.endIndex else { break }
            let tokenStart = index
            while index < line.endIndex, line[index] != " " && line[index] != "\t" {
                index = line.index(after: index)
            }
            tokens.append(String(line[tokenStart..<index]))
        }

        guard tokens.count == 8, index < line.endIndex else {
            return nil
        }

        // Skip the single separator space(s) before filename.
        while index < line.endIndex, line[index] == " " || line[index] == "\t" {
            index = line.index(after: index)
        }
        guard index < line.endIndex else { return nil }

        var name = String(line[index...])
        if isSymlink, let arrowRange = name.range(of: " -> ") {
            name = String(name[..<arrowRange.lowerBound])
        }

        guard !name.isEmpty, name != ".", name != ".." else {
            return nil
        }

        let size = isDirectory ? nil : Int64(tokens[4])
        let modifiedAt = parseUnixDate(month: tokens[5], day: tokens[6], timeOrYear: tokens[7], referenceDate: referenceDate)
        let fullPath = RemotePathUtilities.joinPath(basePath, name)

        return RemoteFileEntry(
            name: name,
            path: fullPath,
            isDirectory: isDirectory,
            size: size,
            modifiedAt: modifiedAt
        )
    }

    /// Parses a `227 Entering Passive Mode (h1,h2,h3,h4,p1,p2)` reply.
    public static func parsePASVResponse(_ message: String) -> (host: String, port: Int)? {
        guard let openParen = message.firstIndex(of: "("),
              let closeParen = message[openParen...].firstIndex(of: ")") else {
            return nil
        }
        let inner = message[message.index(after: openParen)..<closeParen]
        let parts = inner.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 6,
              parts[0...3].allSatisfy({ (0...255).contains($0) }),
              (0...255).contains(parts[4]),
              (0...255).contains(parts[5]) else {
            return nil
        }
        let host = "\(parts[0]).\(parts[1]).\(parts[2]).\(parts[3])"
        let port = (parts[4] << 8) | parts[5]
        guard (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    /// Parses a `229 Entering Extended Passive Mode (|||port|)` reply.
    public static func parseEPSVResponse(_ message: String) -> Int? {
        guard let openParen = message.firstIndex(of: "("),
              let closeParen = message[openParen...].firstIndex(of: ")") else {
            return nil
        }
        let inner = String(message[message.index(after: openParen)..<closeParen])
        guard let delimiter = inner.first else { return nil }
        let parts = inner.split(separator: delimiter, omittingEmptySubsequences: false)
        guard parts.count >= 4, let port = Int(parts[3]), (1...65535).contains(port) else {
            return nil
        }
        return port
    }

    private static func parseMLSDDate(_ raw: String) -> Date? {
        if raw.contains(".") {
            if let date = mlsdFractionFormatter.date(from: String(raw.prefix(18))) {
                return date
            }
        }
        if raw.count >= 14 {
            return mlsdSecondFormatter.date(from: String(raw.prefix(14)))
        }
        return nil
    }

    private static func parseUnixDate(month: String, day: String, timeOrYear: String, referenceDate: Date) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        if timeOrYear.contains(":") {
            let year = Calendar(identifier: .gregorian).component(.year, from: referenceDate)
            formatter.dateFormat = "yyyy MMM d HH:mm"
            return formatter.date(from: "\(year) \(month) \(day) \(timeOrYear)")
        } else {
            formatter.dateFormat = "yyyy MMM d"
            return formatter.date(from: "\(timeOrYear) \(month) \(day)")
        }
    }
}

// MARK: - Per-Server FTP Connection Limiter (<= 2)

/// Enforces Synology DSM's `<= 2` concurrent FTP connections per server.
public actor FTPConnectionLimiter {
    public let maxConcurrent: Int
    private var activeCount: Int = 0
    private var waiters: [CheckedContinuation<Void, Error>] = []

    public init(requestedLimit: Int) {
        self.maxConcurrent = min(max(1, requestedLimit), 2)
    }

    public var currentActiveCount: Int {
        activeCount
    }

    public func acquire() async throws {
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    public func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeCount = max(0, activeCount - 1)
        }
    }
}

// MARK: - Live Network.framework FTP Transport

private final class NWFTPDataChannel: FTPDataChannel, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.symfonium.ios.ftp-data")

    init(connection: NWConnection) {
        self.connection = connection
    }

    func readChunk(maxLength: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: RemoteProviderError.connectionFailed(error.localizedDescription))
                    return
                }
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                    return
                }
                if isComplete {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    func readAll(maxBytes: Int?) async throws -> Data {
        var result = Data()
        while true {
            if let maxBytes, result.count >= maxBytes {
                break
            }
            let toRead = maxBytes.map { min(64 * 1024, $0 - result.count) } ?? (64 * 1024)
            guard let chunk = try await readChunk(maxLength: toRead) else {
                break
            }
            if chunk.isEmpty {
                continue
            }
            result.append(chunk)
        }
        return result
    }

    func close() async {
        connection.cancel()
    }
}

private actor NWFTPClientSession: FTPClientSession {
    private var controlConnection: NWConnection?
    private var receiveBuffer = Data()
    private let queue = DispatchQueue(label: "com.symfonium.ios.ftp-control")

    func connect(host: String, port: Int, useTLS: Bool, timeout: TimeInterval) async throws -> FTPReply {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw RemoteProviderError.invalidURL("ftp://\(host):\(port)")
        }
        let parameters: NWParameters = useTLS ? .tls : .tcp
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        self.controlConnection = connection
        try await startConnection(connection, timeout: timeout)
        return try await readReply(timeout: timeout)
    }

    func sendCommand(_ command: String, timeout: TimeInterval) async throws -> FTPReply {
        guard let connection = controlConnection else {
            throw RemoteProviderError.connectionFailed("FTP control connection is not open.")
        }
        let payload = Data((command + "\r\n").utf8)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: payload, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: RemoteProviderError.connectionFailed(error.localizedDescription))
                } else {
                    continuation.resume()
                }
            })
        }
        return try await readReply(timeout: timeout)
    }

    func upgradeControlToTLS(timeout: TimeInterval) async throws {
        // Explicit FTPS (`AUTH TLS`) upgrades the control socket; if implicit TLS was already negotiated
        // at `connect`, this is a no-op. Full explicit TLS socket upgrade requires re-framing NWConnection.
        _ = timeout
    }

    func openDataChannel(host: String, port: Int, useTLS: Bool, timeout: TimeInterval) async throws -> any FTPDataChannel {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw RemoteProviderError.invalidURL("ftp-data://\(host):\(port)")
        }
        let parameters: NWParameters = useTLS ? .tls : .tcp
        let dataConnection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        try await startConnection(dataConnection, timeout: timeout)
        return NWFTPDataChannel(connection: dataConnection)
    }

    func readReply(timeout: TimeInterval) async throws -> FTPReply {
        guard let connection = controlConnection else {
            throw RemoteProviderError.connectionFailed("FTP control connection is not open.")
        }

        var lines: [String] = []
        var expectedCodePrefix: String?

        while true {
            let line = try await readLine(from: connection, timeout: timeout)
            lines.append(line)

            if line.count >= 3, let code = Int(line.prefix(3)) {
                let fourthIndex = line.index(line.startIndex, offsetBy: 3)
                if fourthIndex == line.endIndex || line[fourthIndex] == " " {
                    if expectedCodePrefix == nil || expectedCodePrefix == String(line.prefix(3)) {
                        return FTPReply(code: code, message: lines.joined(separator: "\n"))
                    }
                } else if line[fourthIndex] == "-", expectedCodePrefix == nil {
                    expectedCodePrefix = String(line.prefix(3))
                }
            }
        }
    }

    func close() async {
        controlConnection?.cancel()
        controlConnection = nil
        receiveBuffer.removeAll()
    }

    private func startConnection(_ connection: NWConnection, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let settled = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(_ result: Result<Void, Error>) {
                let shouldResume = settled.withLock { alreadySettled -> Bool in
                    if alreadySettled { return false }
                    alreadySettled = true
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
                    connection.cancel()
                    finish(.failure(RemoteProviderError.connectionFailed(error.localizedDescription)))
                case .cancelled:
                    finish(.failure(RemoteProviderError.cancelled))
                default:
                    break
                }
            }

            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                connection.cancel()
                finish(.failure(RemoteProviderError.timeout))
            }
        }
    }

    private func readLine(from connection: NWConnection, timeout: TimeInterval) async throws -> String {
        let crlf = Data([0x0D, 0x0A])
        let lf = Data([0x0A])

        while true {
            if let range = receiveBuffer.range(of: crlf) ?? receiveBuffer.range(of: lf) {
                let lineData = receiveBuffer.subdata(in: 0..<range.lowerBound)
                receiveBuffer.removeSubrange(0..<range.upperBound)
                return String(data: lineData, encoding: .utf8)
                    ?? String(decoding: lineData, as: UTF8.self)
            }

            let chunk = try await receiveChunkWithTimeout(connection: connection, timeout: timeout)
            if chunk.isEmpty {
                throw RemoteProviderError.connectionFailed("FTP control connection closed unexpectedly.")
            }
            receiveBuffer.append(chunk)
        }
    }

    private func receiveChunkWithTimeout(connection: NWConnection, timeout: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)

            @Sendable func finish(_ result: Result<Data, Error>) {
                let shouldResume = settled.withLock { alreadySettled -> Bool in
                    if alreadySettled { return false }
                    alreadySettled = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                if let error {
                    finish(.failure(RemoteProviderError.connectionFailed(error.localizedDescription)))
                    return
                }
                if let data, !data.isEmpty {
                    finish(.success(data))
                    return
                }
                if isComplete {
                    finish(.success(Data()))
                } else {
                    finish(.failure(RemoteProviderError.connectionFailed("Empty FTP read.")))
                }
            }

            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(RemoteProviderError.timeout))
            }
        }
    }
}

// MARK: - FTPProvider

/// FTP/FTPS `RemoteMediaProvider` tuned for Synology DS223 (DSM 7.x).
/// - Defaults to port `21`, Passive Mode (`EPSV` / `PASV`, matching DSM `55536–55567`).
/// - Sends `OPTS UTF8 ON` after login; prefers `MLSD` with Unix `LIST` fallback.
/// - Uses `TYPE I` + `REST <offset>` + `RETR` for seekable byte-range audio streaming.
/// - Caps concurrent connections per server at `<= 2` and rejects empty/`guest` logins on Synology presets.
public actor FTPProvider: RemoteMediaProvider {
    public nonisolated let profile: ServerProfile
    public nonisolated let effectiveMaxConnections: Int
    public nonisolated let disallowGuestLogin: Bool

    private let endpointResolver: EndpointResolver
    private let keychainStore: any ServerCredentialStoring
    private let limiter: FTPConnectionLimiter
    private let sessionFactory: FTPClientSessionFactory
    private let stateHandler: RemoteConnectionStateHandler?
    private let logger = Logger(subsystem: "com.symfonium.ios", category: "FTPProvider")

    private var cachedEndpoint: ResolvedEndpoint?

    public init(
        profile: ServerProfile,
        endpointResolver: EndpointResolver = EndpointResolver(),
        keychainStore: any ServerCredentialStoring = KeychainStore(),
        disallowGuestLogin: Bool? = nil,
        sessionFactory: FTPClientSessionFactory? = nil,
        onStateChange: RemoteConnectionStateHandler? = nil
    ) {
        self.profile = profile
        self.effectiveMaxConnections = min(max(1, profile.maxConcurrentConnections), 2)
        self.disallowGuestLogin = disallowGuestLogin ?? Self.isSynologyProfile(profile)
        self.endpointResolver = endpointResolver
        self.keychainStore = keychainStore
        self.limiter = FTPConnectionLimiter(requestedLimit: self.effectiveMaxConnections)
        self.sessionFactory = sessionFactory ?? { NWFTPClientSession() }
        self.stateHandler = onStateChange
    }

    public var activeConnectionCount: Int {
        get async {
            await limiter.currentActiveCount
        }
    }

    // MARK: - RemoteMediaProvider

    public func testConnection() async throws -> ServerCapabilities {
        let credentials = try validatedCredentials()
        let endpoint = try await resolveEndpoint(forceRefresh: true)

        return try await withConnectionSlot {
            try await self.endpointResolver.executeWithSpinUpRetry(
                timeoutSeconds: self.profile.connectionTimeoutSeconds,
                onStateChange: self.stateHandler
            ) { timeout in
                let session = try await self.openAuthenticatedSession(
                    endpoint: endpoint,
                    credentials: credentials,
                    timeout: timeout
                )
                defer { Task { await session.close() } }

                let featReply = try await session.sendCommand("FEAT", timeout: timeout)
                let supportsRest = featReply.message.uppercased().contains("REST STREAM")
                    || featReply.isPositiveCompletion

                self.stateHandler?(.connected(host: endpoint.host, usedFallback: endpoint.usedFallback))
                self.logger.debug("FTP connection verified (fallback=\(endpoint.usedFallback, privacy: .public))")

                return ServerCapabilities(
                    supportsRangeRequests: supportsRest,
                    supportsDirectoryListing: true,
                    supportsStreaming: true,
                    serverBanner: "FTP/FTPS",
                    protocolVersion: self.profile.useTLS ? "FTPS" : "FTP",
                    resolvedHost: endpoint.host,
                    usedFallbackHost: endpoint.usedFallback
                )
            }
        }
    }

    public func listDirectory(path: String) async throws -> [RemoteFileEntry] {
        let credentials = try validatedCredentials()
        let endpoint = try await resolveEndpoint(forceRefresh: false)
        let targetPath = RemotePathUtilities.normalizePath(path)

        return try await withConnectionSlot {
            try await self.endpointResolver.executeWithSpinUpRetry(
                timeoutSeconds: self.profile.connectionTimeoutSeconds,
                onStateChange: self.stateHandler
            ) { timeout in
                let session = try await self.openAuthenticatedSession(
                    endpoint: endpoint,
                    credentials: credentials,
                    timeout: timeout
                )
                defer { Task { await session.close() } }

                let (dataHost, dataPort) = try await self.enterPassiveMode(
                    session: session,
                    controlHost: endpoint.host,
                    timeout: timeout
                )
                let dataChannel = try await session.openDataChannel(
                    host: dataHost,
                    port: dataPort,
                    useTLS: self.profile.useTLS,
                    timeout: timeout
                )

                var useUnixListFallback = false
                let mlsdReply = try await session.sendCommand("MLSD \(targetPath)", timeout: timeout)
                if mlsdReply.code == 500 || mlsdReply.code == 502 || mlsdReply.code == 504 {
                    await dataChannel.close()
                    useUnixListFallback = true
                } else if !mlsdReply.isPositivePreliminary && !mlsdReply.isPositiveCompletion {
                    await dataChannel.close()
                    throw Self.mapFTPError(reply: mlsdReply, path: targetPath)
                }

                if !useUnixListFallback {
                    let payload = try await dataChannel.readAll(maxBytes: nil)
                    await dataChannel.close()
                    _ = try? await session.readReply(timeout: timeout)
                    let text = String(data: payload, encoding: .utf8) ?? String(decoding: payload, as: UTF8.self)
                    return FTPListingParser.parseMLSDResponse(
                        text,
                        basePath: targetPath,
                        ignoredPatterns: self.profile.ignoredDirectoryPatterns
                    )
                }

                // Fallback to Unix LIST when MLSD is unsupported.
                let (listHost, listPort) = try await self.enterPassiveMode(
                    session: session,
                    controlHost: endpoint.host,
                    timeout: timeout
                )
                let listChannel = try await session.openDataChannel(
                    host: listHost,
                    port: listPort,
                    useTLS: self.profile.useTLS,
                    timeout: timeout
                )
                let listReply = try await session.sendCommand("LIST \(targetPath)", timeout: timeout)
                guard listReply.isPositivePreliminary || listReply.isPositiveCompletion else {
                    await listChannel.close()
                    throw Self.mapFTPError(reply: listReply, path: targetPath)
                }
                let listPayload = try await listChannel.readAll(maxBytes: nil)
                await listChannel.close()
                _ = try? await session.readReply(timeout: timeout)
                let listText = String(data: listPayload, encoding: .utf8) ?? String(decoding: listPayload, as: UTF8.self)
                return FTPListingParser.parseUnixListResponse(
                    listText,
                    basePath: targetPath,
                    ignoredPatterns: self.profile.ignoredDirectoryPatterns
                )
            }
        }
    }

    public func stat(path: String) async throws -> RemoteFileEntry {
        let normalized = RemotePathUtilities.normalizePath(path)
        if normalized == "/" {
            return RemoteFileEntry(name: "/", path: "/", isDirectory: true)
        }

        let credentials = try validatedCredentials()
        let endpoint = try await resolveEndpoint(forceRefresh: false)

        return try await withConnectionSlot {
            try await self.endpointResolver.executeWithSpinUpRetry(
                timeoutSeconds: self.profile.connectionTimeoutSeconds,
                onStateChange: self.stateHandler
            ) { timeout in
                let session = try await self.openAuthenticatedSession(
                    endpoint: endpoint,
                    credentials: credentials,
                    timeout: timeout
                )
                defer { Task { await session.close() } }

                let sizeReply = try await session.sendCommand("SIZE \(normalized)", timeout: timeout)
                if sizeReply.code == 213 {
                    let sizeString = sizeReply.message
                        .replacingOccurrences(of: "213", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let size = Int64(sizeString)
                    let name = (normalized as NSString).lastPathComponent
                    return RemoteFileEntry(name: name, path: normalized, isDirectory: false, size: size)
                }

                // Fallback: list parent directory to find the file or directory entry.
                let parent = (normalized as NSString).deletingLastPathComponent
                let parentPath = parent.isEmpty ? "/" : parent
                let entries = try await self.listDirectoryOnSession(
                    session: session,
                    controlHost: endpoint.host,
                    path: parentPath,
                    timeout: timeout
                )
                if let match = entries.first(where: { $0.path == normalized }) {
                    return match
                }
                throw RemoteProviderError.notFound(path: normalized)
            }
        }
    }

    public func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length >= 0 else {
            throw RemoteProviderError.invalidRange(offset: offset, length: length)
        }
        if length == 0 {
            return Data()
        }

        let credentials = try validatedCredentials()
        let endpoint = try await resolveEndpoint(forceRefresh: false)
        let targetPath = RemotePathUtilities.normalizePath(path)

        return try await withConnectionSlot {
            try await self.endpointResolver.executeWithSpinUpRetry(
                timeoutSeconds: self.profile.connectionTimeoutSeconds,
                onStateChange: self.stateHandler
            ) { timeout in
                let session = try await self.openAuthenticatedSession(
                    endpoint: endpoint,
                    credentials: credentials,
                    timeout: timeout
                )
                defer { Task { await session.close() } }

                // Query SIZE to clamp byte range cleanly against EOF.
                let sizeReply = try await session.sendCommand("SIZE \(targetPath)", timeout: timeout)
                let totalSize: Int64?
                if sizeReply.code == 213 {
                    let raw = sizeReply.message
                        .replacingOccurrences(of: "213", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    totalSize = Int64(raw)
                } else {
                    totalSize = nil
                }

                guard let clamped = try RemotePathUtilities.clampByteRange(
                    offset: offset,
                    length: length,
                    totalSize: totalSize
                ) else {
                    return Data()
                }

                let bytesToRead = Int(clamped.end - clamped.start + 1)
                let (dataHost, dataPort) = try await self.enterPassiveMode(
                    session: session,
                    controlHost: endpoint.host,
                    timeout: timeout
                )
                let dataChannel = try await session.openDataChannel(
                    host: dataHost,
                    port: dataPort,
                    useTLS: self.profile.useTLS,
                    timeout: timeout
                )

                if clamped.start > 0 {
                    let restReply = try await session.sendCommand("REST \(clamped.start)", timeout: timeout)
                    guard restReply.isPositiveIntermediate || restReply.isPositiveCompletion else {
                        await dataChannel.close()
                        throw RemoteProviderError.rangeNotSupported
                    }
                }

                let retrReply = try await session.sendCommand("RETR \(targetPath)", timeout: timeout)
                guard retrReply.isPositivePreliminary || retrReply.isPositiveCompletion else {
                    await dataChannel.close()
                    throw Self.mapFTPError(reply: retrReply, path: targetPath)
                }

                let data = try await dataChannel.readAll(maxBytes: bytesToRead)
                await dataChannel.close()
                return data
            }
        }
    }

    public func openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error> {
        guard offset >= 0 else {
            throw RemoteProviderError.invalidRange(offset: offset, length: 0)
        }

        let credentials = try validatedCredentials()
        let endpoint = try await resolveEndpoint(forceRefresh: false)
        let targetPath = RemotePathUtilities.normalizePath(path)

        try await limiter.acquire()
        let timeout = max(15.0, profile.connectionTimeoutSeconds)

        let session: any FTPClientSession
        let dataChannel: any FTPDataChannel
        do {
            session = try await openAuthenticatedSession(
                endpoint: endpoint,
                credentials: credentials,
                timeout: timeout
            )
            let (dataHost, dataPort) = try await enterPassiveMode(
                session: session,
                controlHost: endpoint.host,
                timeout: timeout
            )
            dataChannel = try await session.openDataChannel(
                host: dataHost,
                port: dataPort,
                useTLS: profile.useTLS,
                timeout: timeout
            )

            if offset > 0 {
                let restReply = try await session.sendCommand("REST \(offset)", timeout: timeout)
                guard restReply.isPositiveIntermediate || restReply.isPositiveCompletion else {
                    await dataChannel.close()
                    await session.close()
                    await limiter.release()
                    throw RemoteProviderError.rangeNotSupported
                }
            }

            let retrReply = try await session.sendCommand("RETR \(targetPath)", timeout: timeout)
            guard retrReply.isPositivePreliminary || retrReply.isPositiveCompletion else {
                await dataChannel.close()
                await session.close()
                await limiter.release()
                throw Self.mapFTPError(reply: retrReply, path: targetPath)
            }
        } catch {
            await limiter.release()
            throw error
        }

        let limiterRef = limiter
        return AsyncThrowingStream { continuation in
            let task = Task {
                defer {
                    Task {
                        await dataChannel.close()
                        await session.close()
                        await limiterRef.release()
                    }
                }
                do {
                    while !Task.isCancelled {
                        guard let chunk = try await dataChannel.readChunk(maxLength: 64 * 1024) else {
                            break
                        }
                        if !chunk.isEmpty {
                            continuation.yield(chunk)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Helpers

    private func withConnectionSlot<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await limiter.acquire()
        do {
            let result = try await operation()
            await limiter.release()
            return result
        } catch {
            await limiter.release()
            throw error
        }
    }

    private func resolveEndpoint(forceRefresh: Bool) async throws -> ResolvedEndpoint {
        if !forceRefresh, let cachedEndpoint {
            return cachedEndpoint
        }
        let resolved = try await endpointResolver.resolve(profile: profile, onStateChange: stateHandler)
        cachedEndpoint = resolved
        return resolved
    }

    private func validatedCredentials() throws -> ServerCredentials {
        let stored = try keychainStore.loadCredentials(forServerID: profile.id)
        let username = (stored?.username ?? profile.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = stored?.password ?? ""

        if disallowGuestLogin {
            let lowered = username.lowercased()
            if lowered.isEmpty || lowered == "guest" || lowered == "anonymous" {
                throw RemoteProviderError.authenticationFailed(
                    "Guest or anonymous FTP login is disallowed for Synology NAS profiles. Enter a valid DSM account."
                )
            }
        }

        return ServerCredentials(username: username, password: password)
    }

    private func openAuthenticatedSession(
        endpoint: ResolvedEndpoint,
        credentials: ServerCredentials,
        timeout: TimeInterval
    ) async throws -> any FTPClientSession {
        stateHandler?(.connecting)
        let session = sessionFactory()

        do {
            let greeting = try await session.connect(
                host: endpoint.host,
                port: endpoint.port,
                useTLS: profile.useTLS,
                timeout: timeout
            )
            guard greeting.isPositiveCompletion else {
                throw RemoteProviderError.connectionFailed("Unexpected FTP greeting: \(greeting.code)")
            }

            if profile.useTLS {
                let authReply = try await session.sendCommand("AUTH TLS", timeout: timeout)
                if authReply.code == 234 {
                    try await session.upgradeControlToTLS(timeout: timeout)
                    _ = try await session.sendCommand("PBSZ 0", timeout: timeout)
                    _ = try await session.sendCommand("PROT P", timeout: timeout)
                }
            }

            let userReply = try await session.sendCommand("USER \(credentials.username)", timeout: timeout)
            if userReply.isPositiveIntermediate {
                let passReply = try await session.sendCommand("PASS \(credentials.password)", timeout: timeout)
                guard passReply.isPositiveCompletion else {
                    throw RemoteProviderError.authenticationFailed("FTP login rejected (\(passReply.code)).")
                }
            } else if !userReply.isPositiveCompletion {
                throw RemoteProviderError.authenticationFailed("FTP user rejected (\(userReply.code)).")
            }

            // Enable UTF-8 for CJK filenames and binary mode for byte-exact audio streaming.
            _ = try await session.sendCommand("OPTS UTF8 ON", timeout: timeout)
            let typeReply = try await session.sendCommand("TYPE I", timeout: timeout)
            guard typeReply.isPositiveCompletion else {
                throw RemoteProviderError.connectionFailed("Failed to switch FTP transfer mode to TYPE I.")
            }

            return session
        } catch {
            await session.close()
            throw error
        }
    }

    private func enterPassiveMode(
        session: any FTPClientSession,
        controlHost: String,
        timeout: TimeInterval
    ) async throws -> (host: String, port: Int) {
        let epsvReply = try await session.sendCommand("EPSV", timeout: timeout)
        if epsvReply.code == 229, let port = FTPListingParser.parseEPSVResponse(epsvReply.message) {
            return (controlHost, port)
        }

        let pasvReply = try await session.sendCommand("PASV", timeout: timeout)
        if pasvReply.code == 227, let parsed = FTPListingParser.parsePASVResponse(pasvReply.message) {
            return parsed
        }

        throw RemoteProviderError.connectionFailed("Failed to enter passive FTP mode (EPSV/PASV).")
    }

    private func listDirectoryOnSession(
        session: any FTPClientSession,
        controlHost: String,
        path: String,
        timeout: TimeInterval
    ) async throws -> [RemoteFileEntry] {
        let (dataHost, dataPort) = try await enterPassiveMode(
            session: session,
            controlHost: controlHost,
            timeout: timeout
        )
        let dataChannel = try await session.openDataChannel(
            host: dataHost,
            port: dataPort,
            useTLS: profile.useTLS,
            timeout: timeout
        )
        let mlsdReply = try await session.sendCommand("MLSD \(path)", timeout: timeout)
        if mlsdReply.isPositivePreliminary || mlsdReply.isPositiveCompletion {
            let payload = try await dataChannel.readAll(maxBytes: nil)
            await dataChannel.close()
            _ = try? await session.readReply(timeout: timeout)
            let text = String(data: payload, encoding: .utf8) ?? String(decoding: payload, as: UTF8.self)
            return FTPListingParser.parseMLSDResponse(
                text,
                basePath: path,
                ignoredPatterns: profile.ignoredDirectoryPatterns
            )
        }
        await dataChannel.close()
        return []
    }

    private static func isSynologyProfile(_ profile: ServerProfile) -> Bool {
        let loweredName = profile.name.lowercased()
        return loweredName.contains("synology")
            || loweredName.contains("ds223")
            || profile.ignoredDirectoryPatterns == ServerProfile.defaultSynologyIgnoredPatterns
    }

    private static func mapFTPError(reply: FTPReply, path: String) -> RemoteProviderError {
        switch reply.code {
        case 530:
            return .authenticationFailed("FTP authentication failed (530).")
        case 550:
            return .notFound(path: path)
        case 421, 425, 426:
            return .connectionFailed("FTP transfer/control error (\(reply.code)).")
        default:
            return .serverError(statusCode: reply.code, message: reply.message)
        }
    }
}

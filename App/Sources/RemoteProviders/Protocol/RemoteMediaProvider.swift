import Core
import Foundation

/// Represents a file or directory entry returned by a `RemoteMediaProvider`.
public struct RemoteFileEntry: Sendable, Codable, Hashable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let size: Int64?
    public let modifiedAt: Date?
    public let contentType: String?
    public let etag: String?

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        size: Int64? = nil,
        modifiedAt: Date? = nil,
        contentType: String? = nil,
        etag: String? = nil
    ) {
        self.name = name
        self.path = RemotePathUtilities.normalizePath(path)
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
        self.contentType = contentType
        self.etag = etag
    }
}

/// Capabilities reported by a remote server during `testConnection()`.
public struct ServerCapabilities: Sendable, Codable, Equatable {
    public let supportsRangeRequests: Bool
    public let supportsDirectoryListing: Bool
    public let supportsStreaming: Bool
    public let serverBanner: String?
    public let protocolVersion: String?
    public let resolvedHost: String?
    public let usedFallbackHost: Bool
    public let tlsFingerprintSHA256: String?

    public init(
        supportsRangeRequests: Bool,
        supportsDirectoryListing: Bool = true,
        supportsStreaming: Bool = true,
        serverBanner: String? = nil,
        protocolVersion: String? = nil,
        resolvedHost: String? = nil,
        usedFallbackHost: Bool = false,
        tlsFingerprintSHA256: String? = nil
    ) {
        self.supportsRangeRequests = supportsRangeRequests
        self.supportsDirectoryListing = supportsDirectoryListing
        self.supportsStreaming = supportsStreaming
        self.serverBanner = serverBanner
        self.protocolVersion = protocolVersion
        self.resolvedHost = resolvedHost
        self.usedFallbackHost = usedFallbackHost
        self.tlsFingerprintSHA256 = tlsFingerprintSHA256
    }
}

/// Connection lifecycle state emitted by resolvers and remote providers for UI feedback.
public enum RemoteConnectionState: Sendable, Equatable {
    case idle
    case resolvingEndpoint
    case connecting
    case wakingNAS(attempt: Int)
    case connected(host: String, usedFallback: Bool)
    case failed(String)
}

/// Callback invoked when a provider or resolver transitions connection state.
public typealias RemoteConnectionStateHandler = @Sendable (RemoteConnectionState) -> Void

/// Unified error type for all `RemoteMediaProvider` implementations.
public enum RemoteProviderError: Error, Sendable, Equatable, LocalizedError {
    case quickConnectUnsupported
    case invalidURL(String)
    case endpointUnreachable(primary: String, fallback: String?)
    case authenticationFailed(String?)
    case tlsUntrusted(host: String, port: Int, sha256: String?)
    case notFound(path: String)
    case rangeNotSupported
    case invalidRange(offset: Int64, length: Int)
    case timeout
    case serverError(statusCode: Int, message: String?)
    case parseError(String)
    case connectionFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .quickConnectUnsupported:
            return "Synology QuickConnect (quickconnect.to) is not supported for WebDAV, SMB, or FTP. Use a LAN IP, DDNS hostname, or VPN."
        case .invalidURL(let detail):
            return "Invalid remote URL: \(detail)"
        case .endpointUnreachable(let primary, let fallback):
            if let fallback, !fallback.isEmpty {
                return "Unable to reach primary host (\(primary)) or fallback host (\(fallback))."
            }
            return "Unable to reach host (\(primary))."
        case .authenticationFailed(let detail):
            return detail ?? "Authentication failed. Check your server username and password."
        case .tlsUntrusted(let host, let port, _):
            return "Untrusted TLS certificate for \(host):\(port)."
        case .notFound(let path):
            return "Remote path not found: \(path)"
        case .rangeNotSupported:
            return "Remote server does not support HTTP byte-range requests (206 Partial Content)."
        case .invalidRange(let offset, let length):
            return "Invalid byte range requested (offset: \(offset), length: \(length))."
        case .timeout:
            return "Connection timed out waiting for the remote server."
        case .serverError(let statusCode, let message):
            if let message, !message.isEmpty {
                return "Server error (\(statusCode)): \(message)"
            }
            return "Server returned HTTP/protocol status \(statusCode)."
        case .parseError(let detail):
            return "Failed to parse server response: \(detail)"
        case .connectionFailed(let detail):
            return "Connection failed: \(detail)"
        case .cancelled:
            return "Remote operation was cancelled."
        }
    }
}

/// Protocol-agnostic remote file access interface for WebDAV, SMB, and FTP providers.
public protocol RemoteMediaProvider: Sendable {
    var profile: ServerProfile { get }

    func testConnection() async throws -> ServerCapabilities
    func listDirectory(path: String) async throws -> [RemoteFileEntry]
    func stat(path: String) async throws -> RemoteFileEntry
    func readRange(path: String, offset: Int64, length: Int) async throws -> Data
    func openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error>
}

/// Shared path, ignore-pattern, and byte-range utilities for remote providers.
public enum RemotePathUtilities {
    /// Normalizes a remote POSIX-style path (ensures leading `/`, collapses duplicate slashes,
    /// and strips trailing `/` except for root `"/"`).
    public static func normalizePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }

        var components = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        components.removeAll { $0 == "." }
        if components.isEmpty {
            return "/"
        }
        return "/" + components.joined(separator: "/")
    }

    /// Joins a base path and relative child component into a normalized remote path.
    public static func joinPath(_ base: String, _ component: String) -> String {
        let normalizedBase = normalizePath(base)
        let cleanedComponent = component.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanedComponent.isEmpty else { return normalizedBase }
        if normalizedBase == "/" {
            return normalizePath("/" + cleanedComponent)
        }
        return normalizePath(normalizedBase + "/" + cleanedComponent)
    }

    /// Percent-decodes a UTF-8 URL path cleanly without altering `+` characters.
    public static func percentDecodePath(_ rawPath: String) -> String {
        rawPath.removingPercentEncoding ?? rawPath
    }

    /// Percent-encodes each path segment for safe inclusion in a URL path while preserving `/`.
    public static func percentEncodePath(_ path: String) -> String {
        let normalized = normalizePath(path)
        if normalized == "/" { return "/" }
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: true)
        let encodedSegments = segments.map { segment -> String in
            let str = String(segment)
            return str.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? str
        }
        return "/" + encodedSegments.joined(separator: "/")
    }

    /// Checks if an entry name matches Synology/macOS ignore patterns (e.g. `@eaDir`, `#recycle`, `._*`).
    public static func isIgnored(name: String, patterns: [String]) -> Bool {
        for pattern in patterns where !pattern.isEmpty {
            if pattern.hasPrefix("*") && pattern.hasSuffix("*") && pattern.count >= 2 {
                let needle = String(pattern.dropFirst().dropLast())
                if name.contains(needle) { return true }
            } else if pattern.hasSuffix("*") {
                let prefix = String(pattern.dropLast())
                if name.hasPrefix(prefix) { return true }
            } else if pattern.hasPrefix("*") {
                let suffix = String(pattern.dropFirst())
                if name.hasSuffix(suffix) { return true }
            } else if name == pattern {
                return true
            }
        }
        return false
    }

    /// Clamps a requested byte range `[offset, offset + length - 1]` against an optional `totalSize`.
    /// Returns `nil` when `length == 0` or `offset >= totalSize`.
    /// Throws `RemoteProviderError.invalidRange` when `offset < 0` or `length < 0`.
    public static func clampByteRange(
        offset: Int64,
        length: Int,
        totalSize: Int64?
    ) throws -> (start: Int64, end: Int64)? {
        guard offset >= 0, length >= 0 else {
            throw RemoteProviderError.invalidRange(offset: offset, length: length)
        }
        guard length > 0 else {
            return nil
        }

        let requestedEnd = offset.addingReportingOverflow(Int64(length) - 1)
        let rawEnd = requestedEnd.overflow ? Int64.max : requestedEnd.partialValue

        if let totalSize {
            guard totalSize > 0, offset < totalSize else {
                return nil
            }
            let clampedEnd = min(rawEnd, totalSize - 1)
            return (start: offset, end: clampedEnd)
        }

        return (start: offset, end: rawEnd)
    }
}

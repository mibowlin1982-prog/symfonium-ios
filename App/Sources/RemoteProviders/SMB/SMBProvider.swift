import AMSMB2
import Core
import Foundation
import os

// MARK: - SMB Client Abstraction (for testability without a live SMB server)

/// Abstraction over an `AMSMB2` file handle supporting random-access `pread`.
public protocol SMBFileHandleProtocol: Sendable {
    func pread(offset: UInt64, length: Int) async throws -> Data
    func close() async
}

/// Abstraction over an `AMSMB2` session (`SMB2Manager`) for a single resolved endpoint.
public protocol SMBClientSession: Sendable {
    func listShares() async throws -> [String]
    func connectShare(name: String) async throws
    func disconnectShare() async
    func listDirectory(atPath path: String) async throws -> [RemoteFileEntry]
    func stat(atPath path: String) async throws -> RemoteFileEntry
    func openFileForReading(atPath path: String) async throws -> any SMBFileHandleProtocol
}

/// Factory creating an `SMBClientSession` for a resolved endpoint and optional credentials.
public typealias SMBClientSessionFactory = @Sendable (
    _ endpoint: ResolvedEndpoint,
    _ credentials: ServerCredentials?,
    _ timeoutSeconds: TimeInterval
) throws -> any SMBClientSession

// MARK: - Live AMSMB2 Adapter

private final class AMSMB2FileHandleAdapter: SMBFileHandleProtocol, @unchecked Sendable {
    private let manager: SMB2Manager
    private let path: String

    init(manager: SMB2Manager, path: String) {
        self.manager = manager
        self.path = path
    }

    func pread(offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let end = offset + UInt64(length)
        return try await manager.contents(atPath: path, range: offset..<end)
    }

    func close() async {
        // Range-based reads on SMB2Manager manage file handles per request.
    }
}

private final class AMSMB2ClientSessionAdapter: SMBClientSession, @unchecked Sendable {
    private let manager: SMB2Manager

    init(endpoint: ResolvedEndpoint, credentials: ServerCredentials?, timeoutSeconds: TimeInterval) throws {
        var components = URLComponents()
        components.scheme = "smb"
        components.host = endpoint.host
        components.port = endpoint.port
        guard let url = components.url else {
            throw RemoteProviderError.invalidURL("smb://\(endpoint.host):\(endpoint.port)")
        }

        let urlCredential: URLCredential?
        if let credentials, !credentials.username.isEmpty {
            urlCredential = URLCredential(
                user: credentials.username,
                password: credentials.password,
                persistence: .none
            )
        } else {
            urlCredential = nil
        }

        guard let smbManager = SMB2Manager(url: url, credential: urlCredential) else {
            throw RemoteProviderError.connectionFailed("Unable to initialize SMB2Manager for \(endpoint.host):\(endpoint.port)")
        }
        smbManager.timeout = max(15.0, timeoutSeconds)
        self.manager = smbManager
    }

    func listShares() async throws -> [String] {
        let shares = try await manager.listShares()
        return shares.map(\.name)
    }

    func connectShare(name: String) async throws {
        try await manager.connectShare(name: name)
    }

    func disconnectShare() async {
        try? await manager.disconnectShare()
    }

    func listDirectory(atPath path: String) async throws -> [RemoteFileEntry] {
        let items = try await manager.contentsOfDirectory(atPath: path)
        return items.compactMap { attrs in
            Self.makeEntry(from: attrs, fallbackParentPath: path)
        }
    }

    func stat(atPath path: String) async throws -> RemoteFileEntry {
        let attrs = try await manager.attributesOfItem(atPath: path)
        let normalized = RemotePathUtilities.normalizePath(path)
        let fallbackName = (normalized as NSString).lastPathComponent
        let isDir = (attrs[.isDirectoryKey] as? Bool) ?? false
        let size = (attrs[.fileSizeKey] as? NSNumber)?.int64Value
        let modifiedAt = attrs[.contentModificationDateKey] as? Date
        return RemoteFileEntry(
            name: (attrs[.nameKey] as? String) ?? fallbackName,
            path: normalized,
            isDirectory: isDir,
            size: isDir ? nil : size,
            modifiedAt: modifiedAt
        )
    }

    func openFileForReading(atPath path: String) async throws -> any SMBFileHandleProtocol {
        AMSMB2FileHandleAdapter(manager: manager, path: path)
    }

    private static func makeEntry(from attrs: [URLResourceKey: Any], fallbackParentPath: String) -> RemoteFileEntry? {
        guard let name = attrs[.nameKey] as? String,
              !name.isEmpty,
              name != ".",
              name != ".." else {
            return nil
        }
        let isDir = (attrs[.isDirectoryKey] as? Bool) ?? false
        let size = (attrs[.fileSizeKey] as? NSNumber)?.int64Value
        let modifiedAt = attrs[.contentModificationDateKey] as? Date
        let fullPath = RemotePathUtilities.joinPath(fallbackParentPath, name)
        return RemoteFileEntry(
            name: name,
            path: fullPath,
            isDirectory: isDir,
            size: isDir ? nil : size,
            modifiedAt: modifiedAt
        )
    }
}

// MARK: - SMBProvider

/// SMB2/SMB3 `RemoteMediaProvider` using `AMSMB2` (`SMB2Manager`, port 445) wrapped in a Swift `actor`
/// to serialize share connections and safely reconnect on idle timeout or Wi-Fi/VPN handoff.
/// Supports LAN IP (`smb://192.168.x.x`) and Bonjour/mDNS (`smb://<NAS>.local`), `listShares()`,
/// and `SMB2FileHandle` offset reads (`pread`) for random-access streaming.
public actor SMBProvider: RemoteMediaProvider {
    public nonisolated let profile: ServerProfile

    private let endpointResolver: EndpointResolver
    private let keychainStore: any ServerCredentialStoring
    private let sessionFactory: SMBClientSessionFactory
    private let stateHandler: RemoteConnectionStateHandler?
    private let idleTimeoutSeconds: TimeInterval
    private let logger = Logger(subsystem: "com.symfonium.ios", category: "SMBProvider")

    private var activeEndpoint: ResolvedEndpoint?
    private var activeSession: (any SMBClientSession)?
    private var connectedShare: String?
    private var lastActivityAt: Date?
    private var cachedEntryMetadata: [String: (entry: RemoteFileEntry, cachedAt: Date)] = [:]
    private let metadataCacheTTL: TimeInterval = 120.0

    public init(
        profile: ServerProfile,
        endpointResolver: EndpointResolver = EndpointResolver(),
        keychainStore: any ServerCredentialStoring = KeychainStore(),
        idleTimeoutSeconds: TimeInterval = 120.0,
        sessionFactory: SMBClientSessionFactory? = nil,
        onStateChange: RemoteConnectionStateHandler? = nil
    ) {
        self.profile = profile
        self.endpointResolver = endpointResolver
        self.keychainStore = keychainStore
        self.idleTimeoutSeconds = max(15.0, idleTimeoutSeconds)
        self.sessionFactory = sessionFactory ?? { endpoint, credentials, timeout in
            try AMSMB2ClientSessionAdapter(endpoint: endpoint, credentials: credentials, timeoutSeconds: timeout)
        }
        self.stateHandler = onStateChange
    }

    // MARK: - RemoteMediaProvider

    public func testConnection() async throws -> ServerCapabilities {
        await resetSession()
        let endpoint = try await endpointResolver.resolve(profile: profile, onStateChange: stateHandler)
        stateHandler?(.connecting)

        let shares = try await endpointResolver.executeWithSpinUpRetry(
            timeoutSeconds: profile.connectionTimeoutSeconds,
            onStateChange: stateHandler
        ) { attemptTimeout in
            let session = try await self.createSession(endpoint: endpoint, timeout: attemptTimeout)
            let discoveredShares = try await session.listShares()
            let (targetShare, _) = Self.splitShareAndRelativePath(
                requestedPath: self.profile.basePath,
                defaultBasePath: self.profile.basePath
            )
            if let targetShare {
                try await session.connectShare(name: targetShare)
            }
            await self.activateSession(session, endpoint: endpoint, connectedShare: targetShare)
            return discoveredShares
        }

        stateHandler?(.connected(host: endpoint.host, usedFallback: endpoint.usedFallback))
        logger.debug("SMB connection verified (shares=\(shares.count, privacy: .public), fallback=\(endpoint.usedFallback, privacy: .public))")

        return ServerCapabilities(
            supportsRangeRequests: true,
            supportsDirectoryListing: true,
            supportsStreaming: true,
            serverBanner: "SMB2/3 (\(shares.count) shares)",
            protocolVersion: "SMB2/3",
            resolvedHost: endpoint.host,
            usedFallbackHost: endpoint.usedFallback
        )
    }

    /// Discovers available SMB shares on the server (e.g. `music`, `video`, `homes`).
    public func listShares() async throws -> [String] {
        try await withReconnectRetry { session, _ in
            let shares = try await session.listShares()
            return shares.filter { !RemotePathUtilities.isIgnored(name: $0, patterns: self.profile.ignoredDirectoryPatterns) }
        }
    }

    public func listDirectory(path: String) async throws -> [RemoteFileEntry] {
        let normalizedRequest = RemotePathUtilities.normalizePath(path)
        let (share, relativePath) = Self.splitShareAndRelativePath(
            requestedPath: normalizedRequest,
            defaultBasePath: profile.basePath
        )

        guard let share else {
            // Root "/" with no share in basePath: expose SMB shares as top-level directories.
            let shares = try await listShares()
            return shares.map { shareName in
                RemoteFileEntry(
                    name: shareName,
                    path: RemotePathUtilities.joinPath("/", shareName),
                    isDirectory: true
                )
            }
        }

        return try await withReconnectRetry(share: share) { session, activeShare in
            let entries = try await session.listDirectory(atPath: relativePath)
            let mapped = entries
                .filter { !RemotePathUtilities.isIgnored(name: $0.name, patterns: self.profile.ignoredDirectoryPatterns) }
                .map { entry in
                    let fullPath = Self.combineShareAndRelativePath(share: activeShare, relativePath: entry.path)
                    return RemoteFileEntry(
                        name: entry.name,
                        path: fullPath,
                        isDirectory: entry.isDirectory,
                        size: entry.size,
                        modifiedAt: entry.modifiedAt,
                        contentType: entry.contentType,
                        etag: entry.etag
                    )
                }
            await self.cacheEntries(mapped)
            return mapped
        }
    }

    public func stat(path: String) async throws -> RemoteFileEntry {
        let normalizedRequest = RemotePathUtilities.normalizePath(path)
        let (share, relativePath) = Self.splitShareAndRelativePath(
            requestedPath: normalizedRequest,
            defaultBasePath: profile.basePath
        )

        guard let share else {
            return RemoteFileEntry(name: "/", path: "/", isDirectory: true)
        }

        return try await withReconnectRetry(share: share) { session, activeShare in
            let entry = try await session.stat(atPath: relativePath)
            let mapped = RemoteFileEntry(
                name: entry.name,
                path: Self.combineShareAndRelativePath(share: activeShare, relativePath: entry.path),
                isDirectory: entry.isDirectory,
                size: entry.size,
                modifiedAt: entry.modifiedAt,
                contentType: entry.contentType,
                etag: entry.etag
            )
            await self.cacheEntries([mapped])
            return mapped
        }
    }

    public func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length >= 0 else {
            throw RemoteProviderError.invalidRange(offset: offset, length: length)
        }
        if length == 0 {
            return Data()
        }

        let normalizedRequest = RemotePathUtilities.normalizePath(path)
        let (share, relativePath) = Self.splitShareAndRelativePath(
            requestedPath: normalizedRequest,
            defaultBasePath: profile.basePath
        )
        guard let share, !relativePath.isEmpty, relativePath != "/" else {
            throw RemoteProviderError.notFound(path: normalizedRequest)
        }

        let cachedMeta = cachedEntry(for: normalizedRequest)
        return try await withReconnectRetry(share: share) { session, activeShare in
            let metadata: RemoteFileEntry
            if let cachedMeta, !cachedMeta.isDirectory, cachedMeta.size != nil {
                metadata = cachedMeta
            } else {
                let rawMeta = try await session.stat(atPath: relativePath)
                metadata = RemoteFileEntry(
                    name: rawMeta.name,
                    path: Self.combineShareAndRelativePath(share: activeShare, relativePath: rawMeta.path),
                    isDirectory: rawMeta.isDirectory,
                    size: rawMeta.size,
                    modifiedAt: rawMeta.modifiedAt,
                    contentType: rawMeta.contentType,
                    etag: rawMeta.etag
                )
                await self.cacheEntries([metadata])
            }
            if metadata.isDirectory {
                throw RemoteProviderError.invalidRange(offset: offset, length: length)
            }

            guard let clamped = try RemotePathUtilities.clampByteRange(
                offset: offset,
                length: length,
                totalSize: metadata.size
            ) else {
                return Data()
            }

            let bytesToRead = Int(clamped.end - clamped.start + 1)
            let handle = try await session.openFileForReading(atPath: relativePath)
            defer {
                Task { await handle.close() }
            }

            var buffer = Data()
            buffer.reserveCapacity(bytesToRead)
            var currentOffset = UInt64(clamped.start)
            var remaining = bytesToRead

            while remaining > 0 {
                let chunkSize = min(remaining, 256 * 1024)
                let chunk = try await handle.pread(offset: currentOffset, length: chunkSize)
                if chunk.isEmpty {
                    break
                }
                buffer.append(chunk)
                currentOffset += UInt64(chunk.count)
                remaining -= chunk.count
            }

            return buffer
        }
    }

    public func openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error> {
        guard offset >= 0 else {
            throw RemoteProviderError.invalidRange(offset: offset, length: 0)
        }

        let metadata = try await stat(path: path)
        if metadata.isDirectory {
            throw RemoteProviderError.notFound(path: path)
        }
        let totalSize = metadata.size
        let chunkSize = 128 * 1024

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var currentOffset = offset
                    while !Task.isCancelled {
                        if let totalSize, currentOffset >= totalSize {
                            break
                        }
                        let data = try await self.readRange(path: path, offset: currentOffset, length: chunkSize)
                        if data.isEmpty {
                            break
                        }
                        continuation.yield(data)
                        currentOffset += Int64(data.count)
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

    // MARK: - Path & Share Helpers

    /// Splits a normalized path (e.g. `"/music/Artist/song.flac"`) into `(share: "music", relativePath: "Artist/song.flac")`.
    /// Falls back to `defaultBasePath` if `requestedPath` is `"/"`.
    public static func splitShareAndRelativePath(
        requestedPath: String,
        defaultBasePath: String
    ) -> (share: String?, relativePath: String) {
        let normalizedReq = RemotePathUtilities.normalizePath(requestedPath)
        let effectivePath = (normalizedReq == "/")
            ? RemotePathUtilities.normalizePath(defaultBasePath)
            : normalizedReq

        let components = effectivePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let share = components.first, !share.isEmpty else {
            return (nil, "")
        }
        let relative = components.dropFirst().joined(separator: "/")
        return (share, relative)
    }

    private static func combineShareAndRelativePath(share: String, relativePath: String) -> String {
        let cleanedRelative = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if cleanedRelative.isEmpty {
            return RemotePathUtilities.normalizePath("/" + share)
        }
        if cleanedRelative == share || cleanedRelative.hasPrefix(share + "/") {
            return RemotePathUtilities.normalizePath("/" + cleanedRelative)
        }
        return RemotePathUtilities.normalizePath("/" + share + "/" + cleanedRelative)
    }

    // MARK: - Connection & Reconnect Lifecycle

    private func withReconnectRetry<T: Sendable>(
        share: String? = nil,
        operation: @Sendable (any SMBClientSession, String) async throws -> T
    ) async throws -> T {
        do {
            let (session, activeShare) = try await ensureSession(share: share, forceReconnect: false)
            let result = try await operation(session, activeShare)
            lastActivityAt = Date()
            return result
        } catch {
            guard Self.shouldReconnect(on: error) else {
                throw mapSMBError(error)
            }
            logger.debug("SMB session interrupted or timed out; reconnecting for NAS wake/handoff")
            await resetSession()
            return try await endpointResolver.executeWithSpinUpRetry(
                timeoutSeconds: profile.connectionTimeoutSeconds,
                onStateChange: stateHandler
            ) { _ in
                let (session, activeShare) = try await self.ensureSession(share: share, forceReconnect: true)
                let result = try await operation(session, activeShare)
                await self.touchActivity()
                return result
            }
        }
    }

    private func activateSession(
        _ session: any SMBClientSession,
        endpoint: ResolvedEndpoint,
        connectedShare: String?
    ) {
        self.activeSession = session
        self.activeEndpoint = endpoint
        self.connectedShare = connectedShare
        self.lastActivityAt = Date()
    }

    private func touchActivity() {
        self.lastActivityAt = Date()
    }

    private func cacheEntries(_ entries: [RemoteFileEntry]) {
        let now = Date()
        if cachedEntryMetadata.count > 4000 {
            cachedEntryMetadata = cachedEntryMetadata.filter { now.timeIntervalSince($0.value.cachedAt) <= metadataCacheTTL }
        }
        for entry in entries {
            cachedEntryMetadata[RemotePathUtilities.normalizePath(entry.path)] = (entry, now)
        }
    }

    private func cachedEntry(for normalizedPath: String) -> RemoteFileEntry? {
        guard let item = cachedEntryMetadata[normalizedPath] else { return nil }
        guard Date().timeIntervalSince(item.cachedAt) <= metadataCacheTTL else {
            cachedEntryMetadata.removeValue(forKey: normalizedPath)
            return nil
        }
        return item.entry
    }

    private func ensureSession(
        share: String?,
        forceReconnect: Bool
    ) async throws -> (any SMBClientSession, String) {
        let isIdleExpired: Bool
        if let lastActivityAt {
            isIdleExpired = Date().timeIntervalSince(lastActivityAt) > idleTimeoutSeconds
        } else {
            isIdleExpired = false
        }

        if forceReconnect || isIdleExpired || activeSession == nil || activeEndpoint == nil {
            await resetSession()
            let endpoint = try await endpointResolver.resolve(profile: profile, onStateChange: stateHandler)
            stateHandler?(.connecting)
            let session = try createSession(endpoint: endpoint, timeout: profile.connectionTimeoutSeconds)
            activeEndpoint = endpoint
            activeSession = session
            stateHandler?(.connected(host: endpoint.host, usedFallback: endpoint.usedFallback))
        }

        guard let session = activeSession else {
            throw RemoteProviderError.connectionFailed("SMB session unavailable.")
        }

        let targetShare = share ?? ""
        if !targetShare.isEmpty, connectedShare != targetShare {
            if connectedShare != nil {
                await session.disconnectShare()
            }
            try await session.connectShare(name: targetShare)
            connectedShare = targetShare
        }

        lastActivityAt = Date()
        return (session, targetShare)
    }

    private func createSession(endpoint: ResolvedEndpoint, timeout: TimeInterval) throws -> any SMBClientSession {
        let credentials = try loadCredentials()
        return try sessionFactory(endpoint, credentials, timeout)
    }

    private func loadCredentials() throws -> ServerCredentials? {
        if let stored = try keychainStore.loadCredentials(forServerID: profile.id) {
            return stored
        }
        if let username = profile.username, !username.isEmpty {
            return ServerCredentials(username: username, password: "")
        }
        return nil
    }

    private func resetSession() async {
        if let session = activeSession, connectedShare != nil {
            await session.disconnectShare()
        }
        activeSession = nil
        activeEndpoint = nil
        connectedShare = nil
        lastActivityAt = nil
        cachedEntryMetadata.removeAll()
    }

    private static func shouldReconnect(on error: Error) -> Bool {
        if EndpointResolver.isTransientWakeError(error) {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            let transientCodes: Set<Int> = [
                Int(POSIXErrorCode.ETIMEDOUT.rawValue),
                Int(POSIXErrorCode.ECONNRESET.rawValue),
                Int(POSIXErrorCode.ENOTCONN.rawValue),
                Int(POSIXErrorCode.EPIPE.rawValue),
                Int(POSIXErrorCode.EHOSTUNREACH.rawValue),
                Int(POSIXErrorCode.ENETUNREACH.rawValue)
            ]
            return transientCodes.contains(nsError.code)
        }
        return false
    }

    private func mapSMBError(_ error: Error) -> Error {
        if let providerError = error as? RemoteProviderError {
            return providerError
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == Int(POSIXErrorCode.EACCES.rawValue) || nsError.code == Int(POSIXErrorCode.EPERM.rawValue) {
                return RemoteProviderError.authenticationFailed("SMB authentication or permission denied.")
            }
            if nsError.code == Int(POSIXErrorCode.ENOENT.rawValue) {
                return RemoteProviderError.notFound(path: nsError.localizedDescription)
            }
            if nsError.code == Int(POSIXErrorCode.ETIMEDOUT.rawValue) {
                return RemoteProviderError.timeout
            }
        }
        return RemoteProviderError.connectionFailed(nsError.localizedDescription)
    }
}

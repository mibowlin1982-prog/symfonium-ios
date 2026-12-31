import Foundation

/// Media type assigned to a configured library folder on a remote server.
public enum MediaLibraryKind: String, Sendable, Codable, CaseIterable, Hashable {
    case music
    case audiobook

    public var displayName: String {
        switch self {
        case .music: return "音樂"
        case .audiobook: return "有聲書"
        }
    }
}

/// A remote folder configured as a scanned media library inside a `ServerProfile`.
public struct LibraryFolder: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var path: String
    public var kind: MediaLibraryKind

    public init(id: UUID = UUID(), path: String, kind: MediaLibraryKind = .music) {
        self.id = id
        self.path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        self.kind = kind
    }
}

/// Supported remote file server protocols.
public enum ServerProtocol: String, Sendable, Codable, CaseIterable, Hashable {
    case webdav
    case smb
    case ftp

    /// Default network port for the protocol.
    public func defaultPort(useTLS: Bool) -> Int {
        switch self {
        case .webdav:
            return useTLS ? 5006 : 5005
        case .smb:
            return 445
        case .ftp:
            return 21
        }
    }

    /// Maximum concurrent metadata/scanner connections recommended for Synology DSM.
    public var defaultMaxConcurrentConnections: Int {
        switch self {
        case .webdav, .smb:
            return 4
        case .ftp:
            return 2
        }
    }
}

/// Configuration for a remote NAS or file server with dual-endpoint (LAN + DDNS/VPN) support.
/// Passwords and secrets are never stored in this model; they live exclusively in `KeychainStore`.
public struct ServerProfile: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var name: String
    public var protocolType: ServerProtocol

    /// Primary LAN IP or `.local` mDNS hostname (used on home Wi-Fi to avoid NAT loopback).
    public var primaryHost: String

    /// Optional fallback DDNS, VPN, or external hostname used when off the home LAN.
    public var fallbackHost: String?

    public var port: Int
    public var useTLS: Bool

    /// Enables per-host SHA-256 certificate pinning (e.g., for self-signed Synology DSM HTTPS on port 5006).
    public var pinSelfSignedTLS: Bool

    /// Allows accepting a self-signed TLS certificate for this host (still surfaces fingerprint for TOFU pinning).
    public var allowSelfSignedForHost: Bool

    /// Root share or remote folder path (e.g., "/music").
    public var basePath: String

    /// Configured media-library folders to scan on this server. Defaults to `[LibraryFolder(path: basePath)]`.
    public var libraryFolders: [LibraryFolder]

    /// Effective folders to scan, falling back to `[LibraryFolder(path: basePath, kind: .music)]` when empty.
    public var effectiveLibraryFolders: [LibraryFolder] {
        let nonEmpty = libraryFolders.filter { !$0.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !nonEmpty.isEmpty {
            return nonEmpty
        }
        let fallback = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return [LibraryFolder(path: fallback.isEmpty ? "/" : fallback, kind: .music)]
    }

    /// Non-secret username; password is stored in `KeychainStore` keyed by `id`.
    public var username: String?

    /// Connect/read timeout in seconds. Defaults to >= 15s to tolerate Synology HDD hibernation spin-up.
    public var connectionTimeoutSeconds: TimeInterval

    /// Connection pool cap to avoid exhausting DSM per-IP limits or starving active audio playback.
    public var maxConcurrentConnections: Int

    /// Directory/file patterns excluded during library scanning and folder browsing.
    public var ignoredDirectoryPatterns: [String]

    public var isEnabled: Bool
    public var createdAt: Date
    public var updatedAt: Date

    /// Default Synology DSM & macOS system entries excluded from scanning.
    public static let defaultSynologyIgnoredPatterns: [String] = [
        "@eaDir",
        "#recycle",
        "@SynoResource",
        "@tmp",
        ".DS_Store",
        "._*"
    ]

    public init(
        id: UUID = UUID(),
        name: String,
        protocolType: ServerProtocol,
        primaryHost: String,
        fallbackHost: String? = nil,
        port: Int? = nil,
        useTLS: Bool = true,
        pinSelfSignedTLS: Bool = false,
        allowSelfSignedForHost: Bool = false,
        basePath: String = "/",
        libraryFolders: [LibraryFolder]? = nil,
        username: String? = nil,
        connectionTimeoutSeconds: TimeInterval = 15.0,
        maxConcurrentConnections: Int? = nil,
        ignoredDirectoryPatterns: [String] = ServerProfile.defaultSynologyIgnoredPatterns,
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.protocolType = protocolType
        self.primaryHost = primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fallbackHost = fallbackHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.useTLS = useTLS
        self.port = port ?? protocolType.defaultPort(useTLS: useTLS)
        self.pinSelfSignedTLS = pinSelfSignedTLS
        self.allowSelfSignedForHost = allowSelfSignedForHost
        let normalizedBase = basePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : basePath
        self.basePath = normalizedBase
        if let libraryFolders, !libraryFolders.isEmpty {
            self.libraryFolders = libraryFolders
        } else {
            self.libraryFolders = [LibraryFolder(path: normalizedBase, kind: .music)]
        }
        self.username = username
        self.connectionTimeoutSeconds = max(15.0, connectionTimeoutSeconds)
        let cap = maxConcurrentConnections ?? protocolType.defaultMaxConcurrentConnections
        self.maxConcurrentConnections = min(max(1, cap), protocolType.defaultMaxConcurrentConnections)
        self.ignoredDirectoryPatterns = ignoredDirectoryPatterns
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, protocolType, primaryHost, fallbackHost, port, useTLS
        case pinSelfSignedTLS, allowSelfSignedForHost, basePath, libraryFolders
        case username, connectionTimeoutSeconds, maxConcurrentConnections
        case ignoredDirectoryPatterns, isEnabled, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .name)
        let protocolType = try container.decode(ServerProtocol.self, forKey: .protocolType)
        let primaryHost = try container.decode(String.self, forKey: .primaryHost)
        let fallbackHost = try container.decodeIfPresent(String.self, forKey: .fallbackHost)
        let useTLS = try container.decodeIfPresent(Bool.self, forKey: .useTLS) ?? true
        let port = try container.decodeIfPresent(Int.self, forKey: .port)
        let pinSelfSignedTLS = try container.decodeIfPresent(Bool.self, forKey: .pinSelfSignedTLS) ?? false
        let allowSelfSignedForHost = try container.decodeIfPresent(Bool.self, forKey: .allowSelfSignedForHost) ?? false
        let basePath = try container.decodeIfPresent(String.self, forKey: .basePath) ?? "/"
        let libraryFolders = try container.decodeIfPresent([LibraryFolder].self, forKey: .libraryFolders)
        let username = try container.decodeIfPresent(String.self, forKey: .username)
        let timeout = try container.decodeIfPresent(TimeInterval.self, forKey: .connectionTimeoutSeconds) ?? 15.0
        let maxConn = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentConnections)
        let ignored = try container.decodeIfPresent([String].self, forKey: .ignoredDirectoryPatterns)
            ?? Self.defaultSynologyIgnoredPatterns
        let isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        let updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()

        self.init(
            id: id,
            name: name,
            protocolType: protocolType,
            primaryHost: primaryHost,
            fallbackHost: fallbackHost,
            port: port,
            useTLS: useTLS,
            pinSelfSignedTLS: pinSelfSignedTLS,
            allowSelfSignedForHost: allowSelfSignedForHost,
            basePath: basePath,
            libraryFolders: libraryFolders,
            username: username,
            connectionTimeoutSeconds: timeout,
            maxConcurrentConnections: maxConn,
            ignoredDirectoryPatterns: ignored,
            isEnabled: isEnabled,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    /// Creates a pre-configured `ServerProfile` optimized for a Synology DS223 running DSM 7.x.
    public static func synologyDS223Preset(
        id: UUID = UUID(),
        name: String = "Synology DS223",
        protocolType: ServerProtocol = .webdav,
        primaryLANHost: String,
        fallbackDDNSHost: String? = nil,
        useTLS: Bool = true,
        pinSelfSignedTLS: Bool = true,
        basePath: String = "/music",
        username: String? = nil
    ) -> ServerProfile {
        let effectiveTLS = (protocolType == .smb) ? false : useTLS
        return ServerProfile(
            id: id,
            name: name,
            protocolType: protocolType,
            primaryHost: primaryLANHost,
            fallbackHost: fallbackDDNSHost,
            port: protocolType.defaultPort(useTLS: effectiveTLS),
            useTLS: effectiveTLS,
            pinSelfSignedTLS: effectiveTLS && pinSelfSignedTLS,
            basePath: basePath,
            username: username,
            connectionTimeoutSeconds: 15.0,
            maxConcurrentConnections: protocolType.defaultMaxConcurrentConnections,
            ignoredDirectoryPatterns: defaultSynologyIgnoredPatterns,
            isEnabled: true
        )
    }

    /// Returns `true` if either host points to Synology QuickConnect, which is unsupported by WebDAV/SMB/FTP.
    public var usesQuickConnectHost: Bool {
        Self.isQuickConnectHost(primaryHost) || (fallbackHost.map(Self.isQuickConnectHost) ?? false)
    }

    /// Checks whether a hostname or URL string references `quickconnect.to`.
    public static func isQuickConnectHost(_ host: String) -> Bool {
        host.lowercased().contains("quickconnect.to")
    }
}

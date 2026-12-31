import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import Observation
import os
import RemoteProviders
import UIKit

/// Progress state of a library scan for a single `ServerProfile`.
public enum ScanState: Sendable, Equatable {
    case idle
    case scanning(done: Int, total: Int?)
    case finished(added: Int)
    case failed(String)

    public var isScanning: Bool {
        if case .scanning = self { return true }
        return false
    }
}

/// Shared application environment injected via `.environment(env)` at the root of the SwiftUI hierarchy.
/// Coordinates persistence (`AppDatabase` + `KeychainStore`), remote providers, incremental scanning,
/// artwork caching, audio playback, and dynamic theming.
@MainActor
@Observable
public final class AppEnvironment {
    private static let logger = Logger(subsystem: "com.olien.player", category: "AppEnvironment")

    public let database: AppDatabase
    public let playerEngine: AudioPlayerEngine
    public let themeEngine: SymfoniumThemeEngine
    public let artworkCache: ArtworkCache
    public let offlineCacheManager: OfflineCacheManager
    public let keychainStore: KeychainStore
    public let tlsTrustPolicy: PerHostTLSTrustPolicy

    public private(set) var servers: [ServerProfile] = []
    public private(set) var scanStates: [UUID: ScanState] = [:]
    public private(set) var lastScanDates: [UUID: Date] = [:]
    public private(set) var connectionStates: [UUID: RemoteConnectionState] = [:]

    /// Incrementing counter bumped whenever library rows change (scan finished, favorite toggled, play recorded)
    /// so SwiftUI views can `.task(id: env.libraryVersion)` to refresh cleanly.
    public private(set) var libraryVersion: Int = 0

    /// Optional shared request to switch tabs or expand Now Playing from nested views.
    public var shouldPresentNowPlaying: Bool = false

    private let artworkDirectory: URL
    private let lastScanDatesDefaultsKey = "com.olien.player.lastScanDates.v1"
    private var scanTasks: [UUID: Task<Void, Never>] = [:]
    private var inFlightArtworkHashes: Set<String> = []
    private let providerFactory: @Sendable (
        ServerProfile,
        ServerCredentials?,
        PerHostTLSTrustPolicy,
        RemoteConnectionStateHandler?
    ) -> any RemoteMediaProvider

    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        themeEngine: SymfoniumThemeEngine = SymfoniumThemeEngine(),
        artworkCache: ArtworkCache = ArtworkCache(),
        offlineCacheManager: OfflineCacheManager = OfflineCacheManager(),
        keychainStore: KeychainStore = KeychainStore(),
        tlsTrustPolicy: PerHostTLSTrustPolicy = PerHostTLSTrustPolicy(),
        providerFactory: (@Sendable (
            ServerProfile,
            ServerCredentials?,
            PerHostTLSTrustPolicy,
            RemoteConnectionStateHandler?
        ) -> any RemoteMediaProvider)? = nil
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self.themeEngine = themeEngine
        self.artworkCache = artworkCache
        self.offlineCacheManager = offlineCacheManager
        self.keychainStore = keychainStore
        self.tlsTrustPolicy = tlsTrustPolicy

        let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.artworkDirectory = cachesRoot.appendingPathComponent("Artwork", isDirectory: true)

        let kc = keychainStore
        self.providerFactory = providerFactory ?? { profile, credentials, tlsPolicy, onStateChange in
            Self.makeDefaultProvider(
                profile: profile,
                credentials: credentials,
                keychainStore: kc,
                tlsTrustPolicy: tlsPolicy,
                onStateChange: onStateChange
            )
        }

        loadLastScanDates()

        playerEngine.onTrackChanged = { [weak self] track in
            Task { @MainActor [weak self] in
                await self?.updateNowPlayingThemeAndArtwork(for: track)
            }
        }

        Task { [weak self] in
            await self?.reloadServers()
        }
    }

    // MARK: - Server Management

    /// Reloads all persisted `ServerProfile` rows from `AppDatabase`.
    public func reloadServers() async {
        do {
            let loaded: [ServerProfile] = try await database.dbWriter.read { db in
                try ServerProfile.order(Column("name").asc).fetchAll(db)
            }
            self.servers = loaded
        } catch {
            Self.logger.error("Failed to reload servers: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Persists `profile` to `AppDatabase` and `credentials` (if provided) to `KeychainStore`,
    /// refreshes `servers`, and triggers a library rescan.
    public func saveServer(_ p: ServerProfile, credentials: ServerCredentials?) async throws {
        var profile = p
        profile.updatedAt = Date()
        if let username = credentials?.username, !username.isEmpty {
            profile.username = username
        }

        if let credentials {
            try keychainStore.saveCredentials(credentials, forServerID: profile.id)
        }

        let snapshot = profile
        try await database.dbWriter.write { db in
            try snapshot.save(db)
        }

        await reloadServers()
        libraryVersion &+= 1

        if profile.isEnabled {
            scanTasks[profile.id]?.cancel()
            let serverID = profile.id
            scanTasks[serverID] = Task { [weak self] in
                await self?.rescan(serverID: serverID)
            }
        }
    }

    /// Deletes a server profile, its Keychain credentials, and cascades its indexed tracks.
    public func deleteServer(id: UUID) async {
        scanTasks[id]?.cancel()
        scanTasks.removeValue(forKey: id)
        scanStates.removeValue(forKey: id)
        connectionStates.removeValue(forKey: id)
        lastScanDates.removeValue(forKey: id)
        saveLastScanDates()

        try? keychainStore.deleteCredentials(forServerID: id)

        do {
            try await database.dbWriter.write { db in
                _ = try ServerProfile.deleteOne(db, id: id)
                // Clean up orphaned albums and artists that no longer have tracks.
                try db.execute(sql: """
                    DELETE FROM albums
                    WHERE id NOT IN (SELECT DISTINCT album_id FROM tracks WHERE album_id IS NOT NULL)
                    """)
                try db.execute(sql: """
                    DELETE FROM artists
                    WHERE id NOT IN (SELECT DISTINCT artist_id FROM tracks WHERE artist_id IS NOT NULL)
                      AND id NOT IN (SELECT DISTINCT artist_id FROM albums WHERE artist_id IS NOT NULL)
                    """)
            }
        } catch {
            Self.logger.error("Failed to delete server \(id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }

        await reloadServers()
        libraryVersion &+= 1
    }

    /// Tests connectivity to `p` using optional override `credentials`.
    /// When a server presents an untrusted self-signed certificate, throws
    /// `RemoteProviderError.tlsUntrusted(host:port:sha256:)` so the UI can prompt TOFU pinning.
    public func testConnection(_ p: ServerProfile, credentials: ServerCredentials?) async throws -> ServerCapabilities {
        let serverID = p.id
        let effectiveCreds = credentials ?? (try? keychainStore.loadCredentials(forServerID: serverID))
        let provider = providerFactory(p, effectiveCreds, tlsTrustPolicy) { [weak self] state in
            Task { @MainActor [weak self] in
                self?.connectionStates[serverID] = state
            }
        }
        return try await provider.testConnection()
    }

    /// Persists a user-approved SHA-256 certificate fingerprint (TOFU pinning) for `host:port`.
    public func trustCertificate(sha256: String, forHost host: String, port: Int) throws {
        try tlsTrustPolicy.trustCertificateSHA256(sha256, forHost: host, port: port)
    }

    /// Lists a remote directory using either persisted or draft server credentials (for the folder picker UI).
    public func listRemoteDirectory(
        for server: ServerProfile,
        credentials: ServerCredentials?,
        path: String
    ) async throws -> [RemoteFileEntry] {
        let effectiveCreds = credentials ?? (try? keychainStore.loadCredentials(forServerID: server.id))
        let provider = providerFactory(server, effectiveCreds, tlsTrustPolicy, nil)
        return try await provider.listDirectory(path: path)
    }

    /// Creates a `RemoteMediaProvider` for an existing `serverID`.
    public func makeProvider(for serverID: UUID) async -> (any RemoteMediaProvider)? {
        let profile: ServerProfile? = try? await database.dbWriter.read { db in
            try ServerProfile.fetchOne(
                db,
                sql: "SELECT * FROM server_profiles WHERE id = ? AND is_enabled = 1",
                arguments: [serverID.uuidString]
            )
        }
        guard let profile else { return nil }
        let creds = try? keychainStore.loadCredentials(forServerID: profile.id)
        return providerFactory(profile, creds, tlsTrustPolicy) { [weak self] state in
            Task { @MainActor [weak self] in
                self?.connectionStates[serverID] = state
            }
        }
    }

    // MARK: - Library Scanning

    /// Triggers an incremental scan of all configured media-library folders for `serverID`.
    public func rescan(serverID: UUID) async {
        guard scanStates[serverID]?.isScanning != true else { return }

        let profile: ServerProfile? = try? await database.dbWriter.read { db in
            try ServerProfile.fetchOne(
                db,
                sql: "SELECT * FROM server_profiles WHERE id = ?",
                arguments: [serverID.uuidString]
            )
        }
        guard let profile else {
            scanStates[serverID] = .failed("找不到媒體源設定")
            return
        }

        scanStates[serverID] = .scanning(done: 0, total: nil)
        let creds = try? keychainStore.loadCredentials(forServerID: profile.id)
        let provider = providerFactory(profile, creds, tlsTrustPolicy) { [weak self] state in
            Task { @MainActor [weak self] in
                self?.connectionStates[serverID] = state
            }
        }

        do {
            let scanner = IncrementalLibraryScanner(
                provider: provider,
                database: database,
                tagReader: HeaderOnlyTagReaderAdapter(
                    provider: provider,
                    artworkCache: artworkCache
                ),
                onProgress: { [weak self] done, total in
                    Task { @MainActor [weak self] in
                        self?.scanStates[serverID] = .scanning(done: done, total: total)
                    }
                }
            )
            let result = try await scanner.scan()
            lastScanDates[serverID] = Date()
            saveLastScanDates()
            scanStates[serverID] = .finished(added: result.addedCount)
            libraryVersion &+= 1
        } catch {
            Self.logger.error("Scan failed for \(profile.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            scanStates[serverID] = .failed(error.localizedDescription)
        }
    }

    /// Triggers a scan across all enabled servers sequentially.
    public func rescanAll() async {
        await reloadServers()
        for server in servers where server.isEnabled {
            await rescan(serverID: server.id)
        }
    }

    // MARK: - Playback

    /// Plays `tracks` starting at `startIndex` and updates Now Playing artwork/theme state.
    public func play(tracks: [Track], startIndex: Int = 0) async {
        guard !tracks.isEmpty else { return }
        let clamped = min(max(0, startIndex), tracks.count - 1)
        let targetTrack = tracks[clamped]

        // Record play start in DB asynchronously.
        Task { [weak self] in
            await self?.recordTrackPlay(trackID: targetTrack.id)
        }

        await playerEngine.play(tracks: tracks, startIndex: clamped)
        await updateNowPlayingThemeAndArtwork(for: targetTrack)
    }

    /// Inserts a track immediately after the currently playing track.
    public func playNext(_ track: Track) {
        playerEngine.queue.playNext(track)
    }

    /// Appends tracks to the end of the queue.
    public func enqueue(_ tracks: [Track]) {
        playerEngine.queue.enqueue(tracks)
    }

    // MARK: - Artwork

    /// Returns a cached local thumbnail file URL for `track` if available (or resolves from sidecar artwork).
    public func artworkURL(for track: Track, size: ArtworkSize = .grid300) async -> URL? {
        let hash = effectiveArtworkHash(for: track)
        if let cached = await artworkCache.cachedArtworkURL(albumHash: hash, size: size) {
            return cached
        }
        guard !inFlightArtworkHashes.contains(hash) else {
            return nil
        }
        inFlightArtworkHashes.insert(hash)
        defer { inFlightArtworkHashes.remove(hash) }

        guard let provider = await makeProvider(for: track.serverID) else {
            return nil
        }
        let parentDir = RemotePathUtilities.normalizePath((track.filePath as NSString).deletingLastPathComponent)
        let entries = (try? await provider.listDirectory(path: parentDir)) ?? []
        let resolution = try? await artworkCache.resolveArtwork(
            albumHash: hash,
            albumTitle: track.albumTitle,
            artistName: track.artistName,
            directoryEntries: entries,
            provider: provider
        )
        if case .cached(let gridURL, let nowPlayingURL, _) = resolution {
            return size == .grid300 ? gridURL : nowPlayingURL
        }
        return nil
    }

    /// Resolves embedded or remote sidecar `.lrc` / `.txt` lyrics for `track`.
    public func loadLyrics(for track: Track) async -> ParsedLyrics? {
        guard let provider = await makeProvider(for: track.serverID) else {
            return nil
        }
        let parentDir = RemotePathUtilities.normalizePath((track.filePath as NSString).deletingLastPathComponent)
        let entries = (try? await provider.listDirectory(path: parentDir)) ?? []
        var embeddedLyrics: String?
        if track.hasEmbeddedLyrics {
            let reader = HeaderOnlyTagReader()
            embeddedLyrics = try? await reader.readTags(
                path: track.filePath,
                fileSize: track.fileSize > 0 ? track.fileSize : nil,
                provider: provider
            ).embeddedLyrics
        }
        return await LRCParser.resolveLyrics(
            audioPath: track.filePath,
            embeddedLyrics: embeddedLyrics,
            directoryEntries: entries,
            provider: provider
        )
    }

    /// Returns a cached local thumbnail URL by album hash if already stored on disk.
    public func artworkURL(forHash hash: String?, size: ArtworkSize = .grid300) async -> URL? {
        guard let hash, !hash.isEmpty else { return nil }
        return await artworkCache.cachedArtworkURL(albumHash: hash, size: size)
    }

    /// Synchronous fast-path check for an already-cached thumbnail file on disk.
    public nonisolated func cachedArtworkURLSync(forHash hash: String?, size: ArtworkSize = .grid300) -> URL? {
        guard let hash, !hash.isEmpty else { return nil }
        let url = artworkDirectory.appendingPathComponent("\(hash)_\(size.filenameSuffix).jpg", isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Synchronous fast-path check for an already-cached thumbnail file for `track`.
    public nonisolated func cachedArtworkURLSync(for track: Track, size: ArtworkSize = .grid300) -> URL? {
        let hash = effectiveArtworkHash(for: track)
        return cachedArtworkURLSync(forHash: hash, size: size)
    }

    /// Computes a deterministic artwork hash for `track`, falling back to album/artist hash if unset.
    public nonisolated func effectiveArtworkHash(for track: Track) -> String {
        if let existing = track.artworkHash, !existing.isEmpty {
            return existing
        }
        return ArtworkCache.albumHash(
            albumTitle: track.albumTitle,
            albumArtist: track.albumArtistName ?? track.artistName
        )
    }

    // MARK: - Mutations

    /// Toggles `isFavorite` on `track`, persists to DB, updates `playerEngine`, and bumps `libraryVersion`.
    @discardableResult
    public func toggleFavorite(for track: Track) async -> Bool {
        let nextValue = !track.isFavorite
        let trackID = track.id.uuidString
        do {
            try await database.dbWriter.write { db in
                try db.execute(
                    sql: "UPDATE tracks SET is_favorite = ? WHERE id = ?",
                    arguments: [nextValue, trackID]
                )
            }
            playerEngine.updateCurrentTrackFavorite(nextValue, trackID: track.id)
            libraryVersion &+= 1
        } catch {
            Self.logger.error("Failed to toggle favorite: \(error.localizedDescription, privacy: .public)")
        }
        return nextValue
    }

    /// Records a play event for `trackID` (increments `play_count`, sets `last_played_at`, logs history).
    public func recordTrackPlay(trackID: UUID, durationPlayed: TimeInterval = 0, completed: Bool = false) async {
        let now = Date()
        let entry = PlayHistoryEntry(
            trackID: trackID,
            playedAt: now,
            durationPlayed: durationPlayed,
            completed: completed
        )
        let idString = trackID.uuidString
        do {
            try await database.dbWriter.write { db in
                try db.execute(
                    sql: "UPDATE tracks SET play_count = play_count + 1, last_played_at = ? WHERE id = ?",
                    arguments: [now, idString]
                )
                try entry.insert(db)
            }
            libraryVersion &+= 1
        } catch {
            Self.logger.error("Failed to record play history: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Helpers

    public func updateNowPlayingThemeAndArtwork(for track: Track?) async {
        guard let track else {
            themeEngine.resetToDefault()
            playerEngine.setCurrentArtwork(nil)
            return
        }
        let hash = effectiveArtworkHash(for: track)
        var url = await artworkCache.cachedArtworkURL(albumHash: hash, size: .nowPlaying1000)
        if url == nil {
            url = await artworkCache.cachedArtworkURL(albumHash: hash, size: .grid300)
        }
        if url == nil {
            url = await artworkURL(for: track, size: .nowPlaying1000)
        }
        themeEngine.updateTheme(fromArtworkURL: url, cacheKey: hash)
        if let url {
            let image: UIImage? = await Task.detached(priority: .utility) {
                UIImage(contentsOfFile: url.path)
            }.value
            playerEngine.setCurrentArtwork(image)
        } else {
            playerEngine.setCurrentArtwork(nil)
        }
    }

    private func loadLastScanDates() {
        guard let data = UserDefaults.standard.data(forKey: lastScanDatesDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data) else {
            return
        }
        var map: [UUID: Date] = [:]
        for (key, value) in decoded {
            if let uuid = UUID(uuidString: key) {
                map[uuid] = value
            }
        }
        lastScanDates = map
    }

    private func saveLastScanDates() {
        var map: [String: Date] = [:]
        for (key, value) in lastScanDates {
            map[key.uuidString] = value
        }
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: lastScanDatesDefaultsKey)
        }
    }

    nonisolated private static func makeDefaultProvider(
        profile: ServerProfile,
        credentials: ServerCredentials?,
        keychainStore: KeychainStore,
        tlsTrustPolicy: PerHostTLSTrustPolicy,
        onStateChange: RemoteConnectionStateHandler?
    ) -> any RemoteMediaProvider {
        let credentialStore: any ServerCredentialStoring
        if let credentials {
            credentialStore = StaticCredentialStore(credentials)
        } else {
            credentialStore = keychainStore
        }

        switch profile.protocolType {
        case .webdav:
            return WebDAVProvider(
                profile: profile,
                keychainStore: credentialStore,
                tlsTrustPolicy: tlsTrustPolicy,
                onStateChange: onStateChange
            )
        case .smb:
            return SMBProvider(
                profile: profile,
                keychainStore: credentialStore,
                onStateChange: onStateChange
            )
        case .ftp:
            return FTPProvider(
                profile: profile,
                keychainStore: credentialStore,
                onStateChange: onStateChange
            )
        }
    }
}

/// Bridges `HeaderOnlyTagReader` to `IncrementalLibraryScanner`'s `AudioTagReading` protocol
/// and caches embedded cover art into `ArtworkCache` when present.
private struct HeaderOnlyTagReaderAdapter: AudioTagReading {
    let provider: any RemoteMediaProvider
    let artworkCache: ArtworkCache?
    let reader = HeaderOnlyTagReader()

    func readTags(
        path: String,
        fileSize: Int64?,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        let tags = try await reader.readTags(path: path, fileSize: fileSize, provider: provider)
        let resolvedAlbumArtist = tags.albumArtist ?? tags.artist
        let artHash = ArtworkCache.albumHash(albumTitle: tags.album, albumArtist: resolvedAlbumArtist)

        if let artworkCache {
            let alreadyCached = await artworkCache.cachedArtworkURL(albumHash: artHash, size: .grid300) != nil
            if !alreadyCached {
                var embeddedData = tags.coverArtData
                if embeddedData == nil, let range = tags.coverArtRange {
                    let length = Int(min(Int64(8 * 1024 * 1024), max(0, range.upperBound - range.lowerBound)))
                    if length > 0 {
                        embeddedData = try? await provider.readRange(
                            path: path,
                            offset: range.lowerBound,
                            length: length
                        )
                    }
                }
                if let embeddedData, !embeddedData.isEmpty {
                    _ = try? await artworkCache.storeArtwork(embeddedData, albumHash: artHash)
                }
            }
        }

        return ScannedAudioMetadata(
            title: tags.title,
            artist: tags.artist,
            albumArtist: tags.albumArtist,
            album: tags.album,
            genre: tags.genre,
            trackNumber: tags.trackNumber,
            discNumber: tags.discNumber,
            year: tags.year,
            duration: tags.duration,
            audioFormat: tags.codec,
            bitrate: tags.bitrate,
            sampleRate: tags.sampleRate,
            bitDepth: tags.bitDepth,
            channels: tags.channels,
            replayGainTrackDB: tags.replayGainTrackDB,
            replayGainAlbumDB: tags.replayGainAlbumDB,
            artworkHash: artHash,
            hasEmbeddedLyrics: tags.embeddedLyrics?.isEmpty == false
        )
    }
}

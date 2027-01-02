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

/// Live multi-select bar payload rendered by `RootTabView` strictly above `MiniPlayerBar`.
@MainActor
public struct TrackSelectionBarModel: Identifiable {
    public let id: UUID
    public let selectedCount: Int
    public let totalCount: Int
    public let onSelectAllToggle: () -> Void
    public let onPlay: () -> Void
    public let onPlayNext: () -> Void
    public let onAddToQueue: () -> Void
    public let onAddToPlaylist: () -> Void
    public let onToggleFavorite: (() -> Void)?
    public let onCancel: () -> Void

    public init(
        id: UUID,
        selectedCount: Int,
        totalCount: Int,
        onSelectAllToggle: @escaping () -> Void,
        onPlay: @escaping () -> Void,
        onPlayNext: @escaping () -> Void,
        onAddToQueue: @escaping () -> Void,
        onAddToPlaylist: @escaping () -> Void,
        onToggleFavorite: (() -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.id = id
        self.selectedCount = selectedCount
        self.totalCount = totalCount
        self.onSelectAllToggle = onSelectAllToggle
        self.onPlay = onPlay
        self.onPlayNext = onPlayNext
        self.onAddToQueue = onAddToQueue
        self.onAddToPlaylist = onAddToPlaylist
        self.onToggleFavorite = onToggleFavorite
        self.onCancel = onCancel
    }
}

/// Shared application environment injected via `.environment(env)` at the root of the SwiftUI hierarchy.
/// Coordinates persistence (`AppDatabase` + `KeychainStore`), remote providers, incremental scanning,
/// artwork caching, audio playback, and dynamic theming.
@MainActor
@Observable
public final class AppEnvironment {
    private static let logger = Logger(subsystem: "com.olein.player", category: "AppEnvironment")

    public let database: AppDatabase
    public let playerEngine: AudioPlayerEngine
    public let themeEngine: OleinThemeEngine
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

    /// Internal helper allowing `AppEnvironment` extensions to notify SwiftUI observers of library mutations.
    func bumpLibraryVersion() {
        libraryVersion &+= 1
    }

    /// Optional shared request to switch tabs or expand Now Playing from nested views.
    public var shouldPresentNowPlaying: Bool = false

    /// Active Olein-style multi-select pill bar rendered in `RootTabView.bottomChrome`
    /// so it always floats cleanly above `MiniPlayerBar` and the tab bar on every iOS version.
    public var activeTrackSelectionBar: TrackSelectionBarModel?

    public func clearTrackSelectionBar(ownerID: UUID) {
        if activeTrackSelectionBar?.id == ownerID {
            activeTrackSelectionBar = nil
        }
    }

    /// Persisted search state so closing and reopening Search keeps previous results ready to tap.
    public var lastSearchQuery: String = "" {
        didSet {
            UserDefaults.standard.set(lastSearchQuery, forKey: lastSearchQueryDefaultsKey)
        }
    }
    public var lastSearchFilterState: LibraryFilterState = LibraryFilterState()
    public var lastSearchAlbums: [AlbumSummary] = []
    public var lastSearchArtists: [ArtistSummary] = []
    public var lastSearchTracks: [Track] = []
    /// Recent search queries persisted across app restarts for quick one-tap re-search.
    public private(set) var searchHistory: [String] = []

    private let artworkDirectory: URL
    private let lastScanDatesDefaultsKey = "com.olein.player.lastScanDates.v1"
    private let pendingScanIDsDefaultsKey = "com.olein.player.pendingScanIDs.v1"
    private let lastSearchQueryDefaultsKey = "com.olein.player.lastSearchQuery.v1"
    private let searchHistoryDefaultsKey = "com.olein.player.searchHistory.v1"
    private let maxSearchHistoryCount = 20
    private let artworkSchemaVersionKey = "com.olein.player.artworkSchemaVersion"
    private let currentArtworkSchemaVersion = 2
    private let metadataSchemaVersionKey = "com.olein.player.metadataSchemaVersion"
    private let currentMetadataSchemaVersion = 5
    private let libraryGroupSchemaVersionKey = "com.olein.player.libraryGroupSchemaVersion"
    private let currentLibraryGroupSchemaVersion = 2
    private var pendingScanServerIDs: Set<UUID> = []
    private var scanTasks: [UUID: Task<Void, Never>] = [:]
    private var artworkBackfillTask: Task<Void, Never>?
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
        themeEngine: OleinThemeEngine = OleinThemeEngine(),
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
        loadPendingScanServerIDs()
        self.lastSearchQuery = UserDefaults.standard.string(forKey: lastSearchQueryDefaultsKey) ?? ""
        self.searchHistory = UserDefaults.standard.stringArray(forKey: searchHistoryDefaultsKey) ?? []

        playerEngine.onTrackChanged = { [weak self] track in
            Task { @MainActor [weak self] in
                await self?.updateNowPlayingThemeAndArtwork(for: track)
            }
        }

        Task { [weak self] in
            guard let self else { return }
            await self.runOneTimeMigrationsIfNeeded()
            await self.reloadServers()
            await self.autoResumeScansIfNeeded()
        }
    }

    /// Runs one-time cache/metadata schema migrations safely without removing user favorites or play counts.
    private func runOneTimeMigrationsIfNeeded() async {
        let savedArtworkVersion = UserDefaults.standard.integer(forKey: artworkSchemaVersionKey)
        if savedArtworkVersion < currentArtworkSchemaVersion {
            await artworkCache.purgeAllCachedArtwork()
            ArtworkRefreshCenter.shared.refreshAll()
            UserDefaults.standard.set(currentArtworkSchemaVersion, forKey: artworkSchemaVersionKey)
            AppLogger.shared.info("Artwork", "Purged legacy artwork cache for v\(currentArtworkSchemaVersion) complete-image migration.")
        }

        let savedMetadataVersion = UserDefaults.standard.integer(forKey: metadataSchemaVersionKey)
        if savedMetadataVersion < currentMetadataSchemaVersion {
            do {
                if savedMetadataVersion < 3 {
                    try await database.dbWriter.write { db in
                        try db.execute(sql: """
                            UPDATE tracks
                            SET remote_etag = '__rescan_v5__', modified_at = NULL
                            WHERE artist = 'Unknown Artist'
                               OR LOWER(file_path) LIKE '%.m4a'
                               OR LOWER(file_path) LIKE '%.mp4'
                               OR LOWER(file_path) LIKE '%.alac'
                               OR LOWER(file_path) LIKE '%.aac'
                               OR LOWER(file_path) LIKE '%.mp3'
                            """)
                    }
                } else {
                    // v5: re-read all MP3 tracks to repair UTF-16LE ID3v2 titles/artists truncated by single-byte NUL trimming.
                    try await database.dbWriter.write { db in
                        try db.execute(sql: """
                            UPDATE tracks
                            SET remote_etag = '__rescan_v5__', modified_at = NULL
                            WHERE LOWER(file_path) LIKE '%.mp3'
                            """)
                    }
                }
                // Clear completed scan markers so autoResumeScansIfNeeded re-reads affected tracks.
                lastScanDates.removeAll()
                saveLastScanDates()
                UserDefaults.standard.set(currentMetadataSchemaVersion, forKey: metadataSchemaVersionKey)
                AppLogger.shared.info("Metadata", "Scheduled v\(currentMetadataSchemaVersion) tag re-scan for affected tracks.")
            } catch {
                AppLogger.shared.error("Metadata", "v\(currentMetadataSchemaVersion) migration failed: \(error.localizedDescription)")
            }
        }

        // Local-only album/artist rebuild migration so compilation albums merge immediately
        // without re-scanning tracks over the network.
        let savedGroupVersion = UserDefaults.standard.integer(forKey: libraryGroupSchemaVersionKey)
        if savedGroupVersion < currentLibraryGroupSchemaVersion {
            do {
                try await database.dbWriter.write { db in
                    try IncrementalLibraryScanner.rebuildAlbumsAndArtists(in: db)
                }
                UserDefaults.standard.set(currentLibraryGroupSchemaVersion, forKey: libraryGroupSchemaVersionKey)
                libraryVersion &+= 1
                AppLogger.shared.info("Indexer", "Rebuilt albums & artists locally for v\(currentLibraryGroupSchemaVersion) compilation merging.")
            } catch {
                AppLogger.shared.error("Indexer", "v\(currentLibraryGroupSchemaVersion) album rebuild failed: \(error.localizedDescription)")
            }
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
            AppLogger.shared.error("AppEnvironment", "Failed to reload servers: \(error.localizedDescription)")
        }
    }

    /// Automatically resumes scans that were interrupted before finishing (e.g. crash/force-quit)
    /// or starts the initial scan for any enabled server that has not completed a scan yet.
    private func autoResumeScansIfNeeded() async {
        for server in servers where server.isEnabled {
            if scanStates[server.id]?.isScanning == true {
                continue
            }
            let wasInterrupted = pendingScanServerIDs.contains(server.id)
            let neverFinished = lastScanDates[server.id] == nil
            if wasInterrupted || neverFinished {
                let serverID = server.id
                let reason = wasInterrupted ? "interrupted scan" : "no completed scan recorded"
                AppLogger.shared.info("Scanner", "Auto-resuming scan for '\(server.name)' (\(reason))")
                scanTasks[serverID] = Task { [weak self] in
                    await self?.rescan(serverID: serverID)
                }
            }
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
            let msg = "找不到媒體源設定"
            AppLogger.shared.error("Scanner", "rescan failed: missing profile for \(serverID.uuidString)")
            scanStates[serverID] = .failed(msg)
            return
        }

        pendingScanServerIDs.insert(serverID)
        savePendingScanServerIDs()
        scanStates[serverID] = .scanning(done: 0, total: nil)
        AppLogger.shared.info("Scanner", "Starting scan for '\(profile.name)' (\(profile.protocolType.rawValue), port=\(profile.port))")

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
                    artworkCache: artworkCache,
                    onArtworkCached: { hash in
                        Task { @MainActor in
                            ArtworkRefreshCenter.shared.notifyCached(hash: hash)
                        }
                    }
                ),
                onProgress: { [weak self] done, total in
                    Task { @MainActor [weak self] in
                        self?.scanStates[serverID] = .scanning(done: done, total: total)
                    }
                },
                onBatchPersisted: { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.libraryVersion &+= 1
                    }
                }
            )
            let result = try await scanner.scan()
            pendingScanServerIDs.remove(serverID)
            savePendingScanServerIDs()
            lastScanDates[serverID] = Date()
            saveLastScanDates()
            scanStates[serverID] = .finished(added: result.addedCount)
            libraryVersion &+= 1
            AppLogger.shared.info(
                "Scanner",
                "Scan finished for '\(profile.name)': added=\(result.addedCount) updated=\(result.updatedCount) skipped=\(result.skippedCount) deleted=\(result.deletedCount) failed=\(result.failedPaths.count) dur=\(String(format: "%.1f", result.duration))s"
            )
            if !result.failedPaths.isEmpty {
                AppLogger.shared.warning("Scanner", "Failed paths (\(result.failedPaths.count)): \(result.failedPaths.prefix(5).joined(separator: ", "))")
            }
        } catch {
            Self.logger.error("Scan failed for \(profile.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            AppLogger.shared.error("Scanner", "Scan failed for '\(profile.name)': \(error.localizedDescription)")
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

    /// Reloads library data and cached cover artwork immediately on pull-to-refresh,
    /// and starts a non-blocking background backfill for albums still missing cached covers.
    public func refreshLibraryAndArtwork() async {
        ArtworkRefreshCenter.shared.refreshAll()
        libraryVersion &+= 1
        backfillMissingArtworkInBackground()
    }

    /// Non-blocking backfill that fetches missing cover art (embedded or folder sidecar)
    /// for up to 60 indexed albums so pulled-down screens populate covers promptly.
    private func backfillMissingArtworkInBackground() {
        guard artworkBackfillTask == nil else { return }
        artworkBackfillTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    self?.artworkBackfillTask = nil
                }
            }
            guard let self else { return }
            let candidates: [Track] = (try? await self.database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE artwork_hash IS NOT NULL AND artwork_hash != ''
                        GROUP BY artwork_hash
                        ORDER BY added_at DESC
                        LIMIT 60
                        """
                )
            }) ?? []

            for track in candidates {
                if Task.isCancelled { break }
                let hash = self.effectiveArtworkHash(for: track)
                if self.cachedArtworkURLSync(forHash: hash, size: .grid300) != nil {
                    continue
                }
                _ = await self.artworkURL(for: track, size: .grid300)
            }
        }
    }

    // MARK: - Playback

    /// Plays `tracks` starting at `startIndex` and updates Now Playing artwork/theme state.
    /// Switching to a new album/playlist resets `shuffleMode` and `repeatMode` to `.off` unless `shuffleMode` is explicitly provided.
    public func play(
        tracks: [Track],
        startIndex: Int = 0,
        shuffleMode: ShuffleMode = .off
    ) async {
        guard !tracks.isEmpty else { return }
        let clamped = min(max(0, startIndex), tracks.count - 1)
        let targetTrack = tracks[clamped]

        // Record play start in DB asynchronously.
        Task { [weak self] in
            await self?.recordTrackPlay(trackID: targetTrack.id)
        }

        playerEngine.queue.setQueue(tracks, startIndex: clamped, resetPlaybackModes: true)
        if shuffleMode != .off {
            playerEngine.queue.setShuffleMode(shuffleMode)
        }
        await playerEngine.play(tracks: nil, startIndex: 0)
        await updateNowPlayingThemeAndArtwork(for: targetTrack)
    }

    /// Cycles shuffle mode through `.off -> .queue -> .smart -> .off`.
    /// When entering `.smart`, queries the library for tracks sharing similar genre or artist and populates upcoming tracks.
    @discardableResult
    public func cycleShuffleModeWithSmartRecommendation() async -> (mode: ShuffleMode, addedCount: Int) {
        let nextMode = playerEngine.queue.cycleShuffleMode()
        guard nextMode == .smart else {
            return (nextMode, 0)
        }
        guard let seedTrack = playerEngine.currentTrack else {
            return (.smart, 0)
        }

        let recommendations = await smartShuffleTracks(
            seedTrack: seedTrack,
            excluding: [seedTrack.id],
            limit: 40
        )
        // Guard against rapid taps or track switches while the DB read was running.
        guard playerEngine.queue.shuffleMode == .smart,
              playerEngine.currentTrack?.id == seedTrack.id else {
            return (playerEngine.queue.shuffleMode, 0)
        }
        playerEngine.queue.applySmartShuffleTracks(recommendations)
        return (.smart, recommendations.count)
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

    /// Returns a cached local thumbnail file URL for `track` if available; otherwise extracts
    /// embedded cover art (`APIC`/`PIC`/`covr`/`PICTURE`) or falls back to folder sidecar artwork.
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

        // Priority 1: Extract embedded cover art directly from the audio file header (handles MP3/M4A/FLAC).
        var embeddedData: Data?
        let tagReader = HeaderOnlyTagReader()
        if let tags = try? await tagReader.readTags(
            path: track.filePath,
            fileSize: track.fileSize > 0 ? track.fileSize : nil,
            provider: provider
        ) {
            if let data = tags.coverArtData, !data.isEmpty, ArtworkCache.isCompleteImageData(data) {
                embeddedData = data
            } else if let range = tags.coverArtRange {
                let length = Int(min(Int64(8 * 1024 * 1024), max(0, range.upperBound - range.lowerBound)))
                if length > 0,
                   let fetched = try? await provider.readRange(
                       path: track.filePath,
                       offset: range.lowerBound,
                       length: length
                   ),
                   ArtworkCache.isCompleteImageData(fetched) {
                    embeddedData = fetched
                }
            }
        }

        if let embeddedData,
           let urls = try? await artworkCache.storeArtwork(embeddedData, albumHash: hash) {
            ArtworkRefreshCenter.shared.notifyCached(hash: hash)
            return size == .grid300 ? urls.gridURL : urls.nowPlayingURL
        }

        // Priority 2: Folder sidecar artwork.
        // For CUE sheet albums, always allow same-folder cover images (including non-standard filenames
        // such as `front_scan.jpg` or folders named `Artist - Album [FLAC+CUE]`).
        // For regular tracks, require the parent folder name to match the album title to avoid bleed.
        let parentDir = RemotePathUtilities.normalizePath((track.filePath as NSString).deletingLastPathComponent)
        if track.isCueTrack || Self.folderMatchesAlbum(folderPath: parentDir, albumTitle: track.albumTitle) {
            let entries = (try? await provider.listDirectory(path: parentDir)) ?? []
            if let sidecar = ArtworkCache.findSidecarArtwork(in: entries, allowAnyImageFallback: track.isCueTrack) {
                let length = Int(min(Int64(8 * 1024 * 1024), max(1, sidecar.size ?? Int64(8 * 1024 * 1024))))
                if let sidecarData = try? await provider.readRange(path: sidecar.path, offset: 0, length: length),
                   !sidecarData.isEmpty,
                   let urls = try? await artworkCache.storeArtwork(sidecarData, albumHash: hash) {
                    ArtworkRefreshCenter.shared.notifyCached(hash: hash)
                    return size == .grid300 ? urls.gridURL : urls.nowPlayingURL
                }
            }
        }
        return nil
    }

    /// Force-reloads artwork for an album, strictly prioritizing Disc 1 Track 1's embedded cover
    /// over bonus/single tracks that may carry a different single cover (e.g. Love Story on Uncontrolled).
    @discardableResult
    public func refreshAlbumArtwork(for album: AlbumSummary, tracks: [Track]) async -> Bool {
        let hash = album.effectiveArtworkHash
        let sorted = tracks.sorted { lhs, rhs in
            let lDisc = max(1, lhs.discNumber ?? 1)
            let rDisc = max(1, rhs.discNumber ?? 1)
            if lDisc != rDisc { return lDisc < rDisc }
            let lTrack = lhs.trackNumber ?? Int.max
            let rTrack = rhs.trackNumber ?? Int.max
            if lTrack != rTrack { return lTrack < rTrack }
            return lhs.filePath.localizedCaseInsensitiveCompare(rhs.filePath) == .orderedAscending
        }

        guard let firstServerID = sorted.first?.serverID,
              let provider = await makeProvider(for: firstServerID) else {
            return false
        }

        let tagReader = HeaderOnlyTagReader()
        var probedPaths = Set<String>()
        for track in sorted.prefix(6) where probedPaths.insert(track.filePath).inserted {
            if let tags = try? await tagReader.readTags(
                path: track.filePath,
                fileSize: track.fileSize > 0 ? track.fileSize : nil,
                provider: provider
            ) {
                var imageData: Data?
                if let data = tags.coverArtData, !data.isEmpty, ArtworkCache.isCompleteImageData(data) {
                    imageData = data
                } else if let range = tags.coverArtRange {
                    let length = Int(min(Int64(8 * 1024 * 1024), max(0, range.upperBound - range.lowerBound)))
                    if length > 0,
                       let fetched = try? await provider.readRange(
                           path: track.filePath,
                           offset: range.lowerBound,
                           length: length
                       ),
                       ArtworkCache.isCompleteImageData(fetched) {
                        imageData = fetched
                    }
                }
                if let imageData,
                   (try? await artworkCache.storeArtwork(imageData, albumHash: hash)) != nil {
                    ArtworkRefreshCenter.shared.notifyCached(hash: hash)
                    let sizesStr = tags.coverArtCandidateSizes.map(String.init).joined(separator: ",")
                    AppLogger.shared.info("Artwork", "Manually refreshed album cover (album='\(album.title)', disc=\(track.discNumber ?? 1), track=\(track.trackNumber ?? 0), bytes=\(imageData.count), covrSizes=[\(sizesStr)])")
                    return true
                }
            }
        }

        // Fallback to sidecar (always enabled for CUE albums; folder-matched for regular albums).
        if let firstTrack = sorted.first {
            let parentDir = RemotePathUtilities.normalizePath((firstTrack.filePath as NSString).deletingLastPathComponent)
            let isCueAlbum = sorted.contains(where: \.isCueTrack)
            if isCueAlbum || Self.folderMatchesAlbum(folderPath: parentDir, albumTitle: album.title) {
                let entries = (try? await provider.listDirectory(path: parentDir)) ?? []
                if let sidecar = ArtworkCache.findSidecarArtwork(in: entries, allowAnyImageFallback: isCueAlbum) {
                    let length = Int(min(Int64(8 * 1024 * 1024), max(1, sidecar.size ?? Int64(8 * 1024 * 1024))))
                    if let data = try? await provider.readRange(path: sidecar.path, offset: 0, length: length),
                       (try? await artworkCache.storeArtwork(data, albumHash: hash)) != nil {
                        ArtworkRefreshCenter.shared.notifyCached(hash: hash)
                        return true
                    }
                }
            }
        }
        return false
    }

    // MARK: - Search History Persistence

    public func recordSearchQuery(_ rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = searchHistory.filter { $0.localizedCaseInsensitiveCompare(trimmed) != .orderedSame }
        updated.insert(trimmed, at: 0)
        if updated.count > maxSearchHistoryCount {
            updated = Array(updated.prefix(maxSearchHistoryCount))
        }
        searchHistory = updated
        UserDefaults.standard.set(updated, forKey: searchHistoryDefaultsKey)
    }

    public func removeSearchHistoryItem(_ query: String) {
        let updated = searchHistory.filter { $0 != query }
        searchHistory = updated
        UserDefaults.standard.set(updated, forKey: searchHistoryDefaultsKey)
    }

    public func clearSearchHistory() {
        searchHistory = []
        UserDefaults.standard.removeObject(forKey: searchHistoryDefaultsKey)
    }

    /// Returns `true` when the parent directory name matches the album title (or album title is missing),
    /// guarding against artist-level `cover.jpg` / `folder.jpg` bleeding into unrelated albums.
    nonisolated fileprivate static func folderMatchesAlbum(folderPath: String, albumTitle: String?) -> Bool {
        guard let album = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !album.isEmpty else {
            return true
        }
        var folderName = (folderPath as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerFolder = folderName.lowercased()
        if lowerFolder.hasPrefix("cd") || lowerFolder.hasPrefix("disc") || lowerFolder.hasPrefix("disk") {
            let prefixLen = lowerFolder.hasPrefix("cd") ? 2 : 4
            let suffix = folderName.dropFirst(prefixLen).trimmingCharacters(in: .whitespaces)
            if !suffix.isEmpty && suffix.allSatisfy(\.isNumber) {
                folderName = ((folderPath as NSString).deletingLastPathComponent as NSString).lastPathComponent
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let normFolder = folderName.precomposedStringWithCanonicalMapping.lowercased()
        let normAlbum = album.precomposedStringWithCanonicalMapping.lowercased()
        guard !normFolder.isEmpty, normFolder != "/", normFolder != "music" else {
            return false
        }
        return normFolder.contains(normAlbum) || normAlbum.contains(normFolder)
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

    private func loadPendingScanServerIDs() {
        let raw = UserDefaults.standard.stringArray(forKey: pendingScanIDsDefaultsKey) ?? []
        pendingScanServerIDs = Set(raw.compactMap(UUID.init(uuidString:)))
    }

    private func savePendingScanServerIDs() {
        UserDefaults.standard.set(pendingScanServerIDs.map(\.uuidString), forKey: pendingScanIDsDefaultsKey)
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

/// Tracks album hashes already completed or retried during a single scan pass, and remembers
/// the lowest `(disc, track)` rank that provided the cached artwork so Track 1 Disc 1 can
/// replace a single cover accidentally written earlier by a concurrent bonus track.
private actor ScanArtworkAttemptTracker {
    private var bestTrackRankByHash: [String: Int] = [:]
    private var attemptCounts: [String: Int] = [:]
    private let maxAttemptsPerHash = 4

    /// Lower rank is higher priority (Disc 1 Track 1 = 1001; unknown = 999999).
    static func trackRank(discNumber: Int?, trackNumber: Int?) -> Int {
        guard let trackNumber, trackNumber > 0 else { return 999_999 }
        let disc = max(1, discNumber ?? 1)
        return disc * 1000 + trackNumber
    }

    func shouldAttempt(hash: String, discNumber: Int?, trackNumber: Int?, isAlreadyCached: Bool) -> Bool {
        let rank = Self.trackRank(discNumber: discNumber, trackNumber: trackNumber)
        if let best = bestTrackRankByHash[hash] {
            // Allow Track 1 Disc 1 to replace a cover written by a higher track number.
            return rank < best && rank <= 1001
        }
        if isAlreadyCached {
            // Existing cache on disk from an unknown track: still allow Track 1 Disc 1 to upgrade it once.
            return rank <= 1001
        }
        let count = attemptCounts[hash, default: 0]
        guard count < maxAttemptsPerHash else {
            return false
        }
        attemptCounts[hash] = count + 1
        return true
    }

    func markCompleted(hash: String, discNumber: Int?, trackNumber: Int?) {
        let rank = Self.trackRank(discNumber: discNumber, trackNumber: trackNumber)
        if let existing = bestTrackRankByHash[hash] {
            bestTrackRankByHash[hash] = min(existing, rank)
        } else {
            bestTrackRankByHash[hash] = rank
        }
    }
}

/// Bridges `HeaderOnlyTagReader` to `IncrementalLibraryScanner`'s `AudioTagReading` protocol
/// and caches embedded or folder sidecar cover art into `ArtworkCache` immediately during scanning.
private struct HeaderOnlyTagReaderAdapter: AudioTagReading {
    let provider: any RemoteMediaProvider
    let artworkCache: ArtworkCache?
    let onArtworkCached: (@Sendable (String) -> Void)?
    let tracker = ScanArtworkAttemptTracker()
    let reader = HeaderOnlyTagReader()

    init(
        provider: any RemoteMediaProvider,
        artworkCache: ArtworkCache?,
        onArtworkCached: (@Sendable (String) -> Void)? = nil
    ) {
        self.provider = provider
        self.artworkCache = artworkCache
        self.onArtworkCached = onArtworkCached
    }

    func readTags(
        path: String,
        fileSize: Int64?,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        try await readTags(path: path, fileSize: fileSize, directoryEntries: [], readRange: readRange)
    }

    func readTags(
        path: String,
        fileSize: Int64?,
        directoryEntries: [RemoteScanEntry],
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        let tags = try await reader.readTags(path: path, fileSize: fileSize, provider: provider)
        let parentDir = (path as NSString).deletingLastPathComponent
        let folderName = (parentDir as NSString).lastPathComponent
        let trimmedAlbum = tags.album?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAlbum = (trimmedAlbum?.isEmpty == false ? trimmedAlbum! : nil)
            ?? (folderName.isEmpty || folderName == "/" ? nil : folderName)
        let trimmedArtist = (tags.albumArtist ?? tags.artist)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAlbumArtist = (trimmedArtist?.isEmpty == false ? trimmedArtist! : nil)
            ?? (resolvedAlbum.map { _ in "folder:\(parentDir)" })
        let artHash = ArtworkCache.albumHash(albumTitle: resolvedAlbum, albumArtist: resolvedAlbumArtist)

        if let artworkCache {
            let alreadyCached = await artworkCache.cachedArtworkURL(albumHash: artHash, size: .grid300) != nil
            if await tracker.shouldAttempt(
                hash: artHash,
                discNumber: tags.discNumber,
                trackNumber: tags.trackNumber,
                isAlreadyCached: alreadyCached
            ) {
                var artworkData = tags.coverArtData
                var sourceLabel = "embedded"
                if artworkData == nil, let range = tags.coverArtRange {
                    let length = Int(min(Int64(8 * 1024 * 1024), max(0, range.upperBound - range.lowerBound)))
                    if length > 0 {
                        artworkData = try? await provider.readRange(
                            path: path,
                            offset: range.lowerBound,
                            length: length
                        )
                    }
                }
                // Fallback to sidecar ONLY when folder name matches album title (prevents artist-folder cover bleed).
                if (artworkData == nil || artworkData?.isEmpty == true),
                   !directoryEntries.isEmpty,
                   AppEnvironment.folderMatchesAlbum(folderPath: parentDir, albumTitle: tags.album) {
                    let fileEntries = directoryEntries.map {
                        RemoteFileEntry(
                            name: $0.name,
                            path: $0.path,
                            isDirectory: $0.isDirectory,
                            size: $0.size,
                            modifiedAt: $0.modifiedAt,
                            etag: $0.etag
                        )
                    }
                    if let sidecar = ArtworkCache.findSidecarArtwork(in: fileEntries) {
                        let maxBytes = 8 * 1024 * 1024
                        let length = Int(min(Int64(maxBytes), max(1, sidecar.size ?? Int64(maxBytes))))
                        artworkData = try? await provider.readRange(
                            path: sidecar.path,
                            offset: 0,
                            length: length
                        )
                        sourceLabel = "sidecar"
                    }
                }
                if let artworkData, !artworkData.isEmpty {
                    if (try? await artworkCache.storeArtwork(artworkData, albumHash: artHash)) != nil {
                        await tracker.markCompleted(
                            hash: artHash,
                            discNumber: tags.discNumber,
                            trackNumber: tags.trackNumber
                        )
                        onArtworkCached?(artHash)
                        AppLogger.shared.info(
                            "Artwork",
                            "Cached cover (album='\(resolvedAlbum ?? "?")', src=\(sourceLabel), disc=\(tags.discNumber ?? 1), track=\(tags.trackNumber ?? 0), bytes=\(artworkData.count))"
                        )
                    }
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

    func cacheCueAlbumArtwork(
        albumTitle: String?,
        albumArtist: String?,
        parentDirectory: String,
        directoryEntries: [RemoteScanEntry],
        imagePath: String,
        imageFileSize: Int64?
    ) async -> String? {
        let artHash = ArtworkCache.albumHash(albumTitle: albumTitle, albumArtist: albumArtist)
        guard let artworkCache else { return artHash }

        if await artworkCache.cachedArtworkURL(albumHash: artHash, size: .grid300) != nil {
            return artHash
        }

        // Priority 1: Embedded cover inside the referenced image file (e.g. FLAC PICTURE).
        var artworkData: Data?
        var sourceLabel = "cue-embedded"
        if let tags = try? await reader.readTags(path: imagePath, fileSize: imageFileSize, provider: provider) {
            if let data = tags.coverArtData, !data.isEmpty, ArtworkCache.isCompleteImageData(data) {
                artworkData = data
            } else if let range = tags.coverArtRange {
                let length = Int(min(Int64(8 * 1024 * 1024), max(0, range.upperBound - range.lowerBound)))
                if length > 0,
                   let fetched = try? await provider.readRange(
                       path: imagePath,
                       offset: range.lowerBound,
                       length: length
                   ),
                   ArtworkCache.isCompleteImageData(fetched) {
                    artworkData = fetched
                }
            }
        }

        // Priority 2: Same-folder sidecar artwork (including any non-standard JPG/PNG fallback).
        if (artworkData == nil || artworkData?.isEmpty == true), !directoryEntries.isEmpty {
            let fileEntries = directoryEntries.map {
                RemoteFileEntry(
                    name: $0.name,
                    path: $0.path,
                    isDirectory: $0.isDirectory,
                    size: $0.size,
                    modifiedAt: $0.modifiedAt,
                    etag: $0.etag
                )
            }
            if let sidecar = ArtworkCache.findSidecarArtwork(in: fileEntries, allowAnyImageFallback: true) {
                let maxBytes = 8 * 1024 * 1024
                let length = Int(min(Int64(maxBytes), max(1, sidecar.size ?? Int64(maxBytes))))
                artworkData = try? await provider.readRange(path: sidecar.path, offset: 0, length: length)
                sourceLabel = "cue-sidecar"
            }
        }

        if let artworkData, !artworkData.isEmpty,
           (try? await artworkCache.storeArtwork(artworkData, albumHash: artHash)) != nil {
            onArtworkCached?(artHash)
            AppLogger.shared.info(
                "Artwork",
                "Cached CUE album cover (album='\(albumTitle ?? "?")', src=\(sourceLabel), bytes=\(artworkData.count))"
            )
        }
        return artHash
    }
}

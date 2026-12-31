import Core
import Foundation
import GRDB
import RemoteProviders

/// Lightweight representation of a remote directory entry used by `IncrementalLibraryScanner`.
public struct RemoteScanEntry: Sendable, Hashable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let size: Int64?
    public let modifiedAt: Date?
    public let etag: String?

    public init(
        name: String,
        path: String,
        isDirectory: Bool,
        size: Int64? = nil,
        modifiedAt: Date? = nil,
        etag: String? = nil
    ) {
        self.name = name
        self.path = RemotePathUtilities.normalizePath(path)
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
        self.etag = etag
    }

    public init(fileEntry: RemoteFileEntry) {
        self.init(
            name: fileEntry.name,
            path: fileEntry.path,
            isDirectory: fileEntry.isDirectory,
            size: fileEntry.size,
            modifiedAt: fileEntry.modifiedAt,
            etag: fileEntry.etag
        )
    }
}

/// Protocol abstracting remote directory listing and byte-range reads for `IncrementalLibraryScanner`.
public protocol RemoteScanSource: Sendable {
    func listDirectory(path: String) async throws -> [RemoteScanEntry]
    func readRange(path: String, offset: Int64, length: Int) async throws -> Data
}

/// Adapts any `RemoteMediaProvider` to `RemoteScanSource`.
public struct RemoteMediaProviderScanAdapter: RemoteScanSource {
    private let provider: any RemoteMediaProvider

    public init(provider: any RemoteMediaProvider) {
        self.provider = provider
    }

    public func listDirectory(path: String) async throws -> [RemoteScanEntry] {
        let entries = try await provider.listDirectory(path: path)
        return entries.map(RemoteScanEntry.init(fileEntry:))
    }

    public func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        try await provider.readRange(path: path, offset: offset, length: length)
    }
}

/// Metadata extracted from a remote audio file header.
public struct ScannedAudioMetadata: Sendable, Equatable {
    public var title: String?
    public var artist: String?
    public var albumArtist: String?
    public var album: String?
    public var genre: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var duration: TimeInterval?
    public var audioFormat: String?
    public var bitrate: Int?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var channels: Int?
    public var replayGainTrackDB: Double?
    public var replayGainAlbumDB: Double?
    public var artworkHash: String?
    public var hasEmbeddedLyrics: Bool

    public init(
        title: String? = nil,
        artist: String? = nil,
        albumArtist: String? = nil,
        album: String? = nil,
        genre: String? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        year: Int? = nil,
        duration: TimeInterval? = nil,
        audioFormat: String? = nil,
        bitrate: Int? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        channels: Int? = nil,
        replayGainTrackDB: Double? = nil,
        replayGainAlbumDB: Double? = nil,
        artworkHash: String? = nil,
        hasEmbeddedLyrics: Bool = false
    ) {
        self.title = title
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.genre = genre
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.year = year
        self.duration = duration
        self.audioFormat = audioFormat
        self.bitrate = bitrate
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.replayGainTrackDB = replayGainTrackDB
        self.replayGainAlbumDB = replayGainAlbumDB
        self.artworkHash = artworkHash
        self.hasEmbeddedLyrics = hasEmbeddedLyrics
    }
}

/// Protocol for header-only audio tag readers (e.g. `HeaderOnlyTagReader`).
public protocol AudioTagReading: Sendable {
    func readTags(
        path: String,
        fileSize: Int64?,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata
}

/// Default fallback tag reader that infers basic title and format from the file path.
public struct FilenameFallbackTagReader: AudioTagReading {
    public init() {}

    public func readTags(
        path: String,
        fileSize: Int64?,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        let fileName = (path as NSString).lastPathComponent
        let title = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension.uppercased()
        return ScannedAudioMetadata(
            title: title.isEmpty ? fileName : title,
            audioFormat: ext.isEmpty ? "UNKNOWN" : ext
        )
    }
}

/// Summary of an incremental library scan run.
public struct IncrementalScanResult: Sendable, Equatable {
    public let addedCount: Int
    public let updatedCount: Int
    public let skippedCount: Int
    public let deletedCount: Int
    public let failedPaths: [String]
    public let duration: TimeInterval

    public init(
        addedCount: Int,
        updatedCount: Int,
        skippedCount: Int,
        deletedCount: Int,
        failedPaths: [String] = [],
        duration: TimeInterval
    ) {
        self.addedCount = addedCount
        self.updatedCount = updatedCount
        self.skippedCount = skippedCount
        self.deletedCount = deletedCount
        self.failedPaths = failedPaths
        self.duration = duration
    }
}

/// Progress callback emitted by `IncrementalLibraryScanner` (`done` tracks processed, `total` if discovery finished).
public typealias ScanProgressHandler = @Sendable (_ done: Int, _ total: Int?) -> Void

/// Actor that incrementally scans a remote `ServerProfile` into `AppDatabase`,
/// enforcing Synology exclusion rules and protocol-specific concurrency caps.
public actor IncrementalLibraryScanner {
    private let profile: ServerProfile
    private let source: any RemoteScanSource
    private let database: AppDatabase
    private let tagReader: any AudioTagReading
    private let exclusionFilter: SynologyExclusionFilter
    private let onProgress: ScanProgressHandler?

    /// Effective concurrency cap (`<= 4` for WebDAV/SMB, `<= 2` for FTP).
    public nonisolated let maxConcurrentRequests: Int

    public init(
        provider: any RemoteMediaProvider,
        database: AppDatabase,
        tagReader: any AudioTagReading = FilenameFallbackTagReader(),
        onProgress: ScanProgressHandler? = nil
    ) {
        self.init(
            profile: provider.profile,
            source: RemoteMediaProviderScanAdapter(provider: provider),
            database: database,
            tagReader: tagReader,
            onProgress: onProgress
        )
    }

    public init(
        profile: ServerProfile,
        source: any RemoteScanSource,
        database: AppDatabase,
        tagReader: any AudioTagReading = FilenameFallbackTagReader(),
        onProgress: ScanProgressHandler? = nil
    ) {
        self.profile = profile
        self.source = source
        self.database = database
        self.tagReader = tagReader
        self.onProgress = onProgress
        self.exclusionFilter = SynologyExclusionFilter(excludedPatterns: profile.ignoredDirectoryPatterns)
        self.maxConcurrentRequests = min(
            max(1, profile.maxConcurrentConnections),
            profile.protocolType.defaultMaxConcurrentConnections
        )
    }

    /// Performs an incremental scan across all `profile.effectiveLibraryFolders`:
    /// 1. Recursively lists non-excluded directories (throttled to `maxConcurrentRequests`).
    /// 2. Diffs `remote_etag` / `modified_at` + `file_size` against `AppDatabase`.
    /// 3. Reads header tags only for added or modified tracks (throttled to `maxConcurrentRequests`).
    /// 4. Inserts added, updates modified, skips unchanged, and prunes deleted tracks.
    /// 5. Aggregates `artists` and `albums` rows and links `artist_id` / `album_id` on every track.
    public func scan() async throws -> IncrementalScanResult {
        let start = Date()
        let folderRoots = profile.effectiveLibraryFolders.map {
            RemotePathUtilities.normalizePath($0.path)
        }
        var uniqueRoots: [String] = []
        for root in folderRoots where !uniqueRoots.contains(root) {
            uniqueRoots.append(root)
        }

        // 1. Load existing tracks for this server indexed by normalized filePath.
        let existingTracks: [Track] = try await database.dbWriter.read { db in
            try Track
                .filter(Column("server_id") == profile.id.uuidString)
                .fetchAll(db)
        }
        var existingByPath: [String: Track] = [:]
        existingByPath.reserveCapacity(existingTracks.count)
        for track in existingTracks {
            existingByPath[RemotePathUtilities.normalizePath(track.filePath)] = track
        }

        // 2. Recursively discover audio files across all configured library folders.
        var allAudioFiles: [RemoteScanEntry] = []
        var discoveredByPath: [String: RemoteScanEntry] = [:]
        var discoveryFailedPaths: [String] = []
        var lastDiscoveryError: Error?
        var succeededRoots = 0

        for rootPath in uniqueRoots {
            do {
                let discovery = try await discoverAudioFiles(rootPath: rootPath)
                succeededRoots += 1
                discoveryFailedPaths.append(contentsOf: discovery.failedPaths)
                for entry in discovery.audioFiles {
                    if discoveredByPath[entry.path] == nil {
                        discoveredByPath[entry.path] = entry
                        allAudioFiles.append(entry)
                    }
                }
            } catch {
                lastDiscoveryError = error
                discoveryFailedPaths.append(rootPath)
            }
        }

        // If every configured root failed, surface the error to caller.
        if succeededRoots == 0, let lastDiscoveryError {
            throw lastDiscoveryError
        }

        // 3. Diff against existing DB records.
        var toFetch: [(entry: RemoteScanEntry, existing: Track?)] = []
        var skippedCount = 0

        for entry in allAudioFiles {
            if let existing = existingByPath[entry.path] {
                if Self.isUnchanged(existing: existing, remote: entry) {
                    skippedCount += 1
                } else {
                    toFetch.append((entry: entry, existing: existing))
                }
            } else {
                toFetch.append((entry: entry, existing: nil))
            }
        }

        // Identify deleted tracks (present in DB but absent from remote scan).
        let deletedTracks = existingByPath.values.filter { existing in
            let normalized = RemotePathUtilities.normalizePath(existing.filePath)
            return discoveredByPath[normalized] == nil
        }

        onProgress?(0, toFetch.count)

        // 4. Fetch header-only tags for added/modified tracks with bounded concurrency.
        let fetched = await fetchTagsConcurrently(items: toFetch, progressHandler: onProgress)

        var addedTracks: [Track] = []
        var updatedTracks: [Track] = []
        var failedPaths = discoveryFailedPaths

        for item in fetched {
            switch item {
            case .added(let track):
                addedTracks.append(track)
            case .updated(let track):
                updatedTracks.append(track)
            case .failed(let path):
                failedPaths.append(path)
            }
        }

        // 5. Persist track changes atomically and rebuild album/artist aggregates.
        let addedSnapshot = addedTracks
        let updatedSnapshot = updatedTracks
        try await database.dbWriter.write { db in
            for track in addedSnapshot {
                try track.insert(db)
            }
            for track in updatedSnapshot {
                try track.update(db)
            }
            for track in deletedTracks {
                try track.delete(db)
            }
            try Self.rebuildAlbumsAndArtists(in: db)
        }

        onProgress?(toFetch.count, toFetch.count)

        return IncrementalScanResult(
            addedCount: addedTracks.count,
            updatedCount: updatedTracks.count,
            skippedCount: skippedCount,
            deletedCount: deletedTracks.count,
            failedPaths: failedPaths,
            duration: Date().timeIntervalSince(start)
        )
    }

    // MARK: - Album & Artist Aggregation

    /// Recomputes `artists` and `albums` rows from all indexed `tracks` and updates foreign keys
    /// (`artist_id`, `album_id`, `artwork_hash`), preserving existing album/artist IDs whenever possible.
    public static func rebuildAlbumsAndArtists(in db: Database) throws {
        let allTracks = try Track.fetchAll(db)
        let existingArtists = try Artist.fetchAll(db)
        let existingAlbums = try Album.fetchAll(db)

        var artistIDByKey: [String: UUID] = [:]
        for artist in existingArtists {
            let key = normalizeGroupKey(artist.name)
            artistIDByKey[key] = artist.id
        }

        var albumByKey: [String: Album] = [:]
        for album in existingAlbums {
            let key = albumGroupKey(title: album.title, albumArtist: album.albumArtist)
            albumByKey[key] = album
        }

        struct ArtistAgg {
            var id: UUID
            var name: String
            var isAlbumArtist: Bool
            var albumKeys: Set<String>
            var trackCount: Int
            var artworkHash: String?
        }

        struct AlbumAgg {
            var id: UUID
            var title: String
            var albumArtist: String
            var artistID: UUID
            var year: Int?
            var genre: String?
            var trackCount: Int
            var totalDuration: TimeInterval
            var artworkHash: String?
            var addedAt: Date
        }

        var artistAggs: [String: ArtistAgg] = [:]
        var albumAggs: [String: AlbumAgg] = [:]
        var trackLinks: [(trackID: String, albumID: UUID, artistID: UUID, artworkHash: String)] = []

        for track in allTracks {
            let artistDisplay = normalizedNonEmpty(track.albumArtistName)
                ?? normalizedNonEmpty(track.artistName)
                ?? "Unknown Artist"
            let trackArtistDisplay = normalizedNonEmpty(track.artistName) ?? artistDisplay
            let albumDisplay = normalizedNonEmpty(track.albumTitle) ?? inferredAlbumTitle(from: track.filePath)

            let artistKey = normalizeGroupKey(artistDisplay)
            let artistID = artistIDByKey[artistKey] ?? UUID()
            artistIDByKey[artistKey] = artistID

            let artHash = normalizedNonEmpty(track.artworkHash)
                ?? ArtworkCache.albumHash(albumTitle: albumDisplay, albumArtist: artistDisplay)

            let albumKey = albumGroupKey(title: albumDisplay, albumArtist: artistDisplay)
            var albumAgg = albumAggs[albumKey] ?? {
                let existing = albumByKey[albumKey]
                return AlbumAgg(
                    id: existing?.id ?? UUID(),
                    title: albumDisplay,
                    albumArtist: artistDisplay,
                    artistID: artistID,
                    year: track.year ?? existing?.year,
                    genre: normalizedNonEmpty(track.genre) ?? existing?.genre,
                    trackCount: 0,
                    totalDuration: 0,
                    artworkHash: existing?.artworkHash ?? artHash,
                    addedAt: existing?.addedAt ?? track.addedAt
                )
            }()

            albumAgg.trackCount += 1
            albumAgg.totalDuration += max(0, track.duration)
            if albumAgg.year == nil { albumAgg.year = track.year }
            if albumAgg.genre == nil { albumAgg.genre = normalizedNonEmpty(track.genre) }
            if albumAgg.artworkHash == nil { albumAgg.artworkHash = artHash }
            if track.addedAt < albumAgg.addedAt { albumAgg.addedAt = track.addedAt }
            albumAggs[albumKey] = albumAgg

            var artistAgg = artistAggs[artistKey] ?? ArtistAgg(
                id: artistID,
                name: artistDisplay,
                isAlbumArtist: true,
                albumKeys: [],
                trackCount: 0,
                artworkHash: artHash
            )
            artistAgg.albumKeys.insert(albumKey)
            artistAgg.trackCount += 1
            if artistAgg.artworkHash == nil { artistAgg.artworkHash = artHash }
            artistAggs[artistKey] = artistAgg

            // Track-specific artist if different from album artist.
            let trackArtistKey = normalizeGroupKey(trackArtistDisplay)
            let resolvedTrackArtistID: UUID
            if trackArtistKey != artistKey {
                let tid = artistIDByKey[trackArtistKey] ?? UUID()
                artistIDByKey[trackArtistKey] = tid
                var tAgg = artistAggs[trackArtistKey] ?? ArtistAgg(
                    id: tid,
                    name: trackArtistDisplay,
                    isAlbumArtist: false,
                    albumKeys: [],
                    trackCount: 0,
                    artworkHash: artHash
                )
                tAgg.albumKeys.insert(albumKey)
                tAgg.trackCount += 1
                if tAgg.artworkHash == nil { tAgg.artworkHash = artHash }
                artistAggs[trackArtistKey] = tAgg
                resolvedTrackArtistID = tid
            } else {
                resolvedTrackArtistID = artistID
            }

            trackLinks.append((
                trackID: track.id.uuidString,
                albumID: albumAgg.id,
                artistID: resolvedTrackArtistID,
                artworkHash: albumAgg.artworkHash ?? artHash
            ))
        }

        // Upsert artists and remove stale ones.
        let validArtistIDs = Set(artistAggs.values.map { $0.id.uuidString })
        for agg in artistAggs.values {
            let record = Artist(
                id: agg.id,
                name: agg.name,
                sortName: agg.name,
                isAlbumArtist: agg.isAlbumArtist,
                albumCount: agg.albumKeys.count,
                trackCount: agg.trackCount,
                artworkHash: agg.artworkHash
            )
            try record.save(db)
        }

        // Upsert albums and remove stale ones.
        let validAlbumIDs = Set(albumAggs.values.map { $0.id.uuidString })
        for agg in albumAggs.values {
            let record = Album(
                id: agg.id,
                title: agg.title,
                albumArtist: agg.albumArtist,
                artistID: agg.artistID,
                year: agg.year,
                genre: agg.genre,
                trackCount: agg.trackCount,
                totalDuration: agg.totalDuration,
                artworkHash: agg.artworkHash,
                addedAt: agg.addedAt
            )
            try record.save(db)
        }

        // Update tracks' foreign keys and artwork hash.
        for link in trackLinks {
            try db.execute(
                sql: "UPDATE tracks SET album_id = ?, artist_id = ?, artwork_hash = ? WHERE id = ?",
                arguments: [link.albumID.uuidString, link.artistID.uuidString, link.artworkHash, link.trackID]
            )
        }

        // Delete orphaned albums and artists.
        for album in existingAlbums where !validAlbumIDs.contains(album.id.uuidString) {
            try db.execute(sql: "DELETE FROM albums WHERE id = ?", arguments: [album.id.uuidString])
        }
        for artist in existingArtists where !validArtistIDs.contains(artist.id.uuidString) {
            try db.execute(sql: "DELETE FROM artists WHERE id = ?", arguments: [artist.id.uuidString])
        }
    }

    private static func normalizeGroupKey(_ raw: String) -> String {
        raw.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func albumGroupKey(title: String, albumArtist: String) -> String {
        "\(normalizeGroupKey(albumArtist))|\(normalizeGroupKey(title))"
    }

    private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func inferredAlbumTitle(from filePath: String) -> String {
        let parent = (filePath as NSString).deletingLastPathComponent
        let folderName = (parent as NSString).lastPathComponent
        if folderName.isEmpty || folderName == "/" {
            return "Single"
        }
        return folderName
    }

    // MARK: - Incremental Diffing

    /// Returns `true` when `existing` matches `remote` on `fileSize` and `remoteETag` or `modifiedAt`.
    static func isUnchanged(existing: Track, remote: RemoteScanEntry) -> Bool {
        let remoteSize = remote.size ?? 0
        guard existing.fileSize == remoteSize else {
            return false
        }

        if let remoteETag = remote.etag, let existingETag = existing.remoteETag {
            return remoteETag == existingETag
        }

        if let remoteModified = remote.modifiedAt, let existingModified = existing.modifiedAt {
            return abs(remoteModified.timeIntervalSince(existingModified)) < 1.0
        }

        // If neither side provides ETag or modifiedAt, fall back to size match when both are nil.
        return remote.etag == nil
            && existing.remoteETag == nil
            && remote.modifiedAt == nil
            && existing.modifiedAt == nil
    }

    // MARK: - Throttled Directory Traversal

    private struct DiscoveryOutput: Sendable {
        var audioFiles: [RemoteScanEntry]
        var failedPaths: [String]
    }

    private func discoverAudioFiles(rootPath: String) async throws -> DiscoveryOutput {
        var pendingDirectories: [String] = [rootPath]
        var audioFiles: [RemoteScanEntry] = []
        var failedPaths: [String] = []
        var isRoot = true

        while !pendingDirectories.isEmpty {
            let batchCount = min(maxConcurrentRequests, pendingDirectories.count)
            let batch = Array(pendingDirectories.prefix(batchCount))
            pendingDirectories.removeFirst(batchCount)

            let results: [(path: String, entries: [RemoteScanEntry]?, error: Error?)] =
                await withTaskGroup(of: (String, [RemoteScanEntry]?, Error?).self) { group in
                    for dirPath in batch {
                        let source = self.source
                        group.addTask {
                            do {
                                let entries = try await source.listDirectory(path: dirPath)
                                return (dirPath, entries, nil)
                            } catch {
                                return (dirPath, nil, error)
                            }
                        }
                    }
                    var collected: [(String, [RemoteScanEntry]?, Error?)] = []
                    for await result in group {
                        collected.append(result)
                    }
                    return collected
                }

            for (dirPath, entries, error) in results {
                if let error {
                    if isRoot && dirPath == rootPath {
                        throw error
                    }
                    failedPaths.append(dirPath)
                    continue
                }
                guard let entries else { continue }

                for entry in entries {
                    guard !exclusionFilter.shouldExclude(name: entry.name),
                          !exclusionFilter.shouldExclude(path: entry.path) else {
                        continue
                    }
                    if entry.isDirectory {
                        pendingDirectories.append(entry.path)
                    } else if exclusionFilter.isSupportedAudioFile(name: entry.name) {
                        audioFiles.append(entry)
                    }
                }
            }
            isRoot = false
        }

        return DiscoveryOutput(audioFiles: audioFiles, failedPaths: failedPaths)
    }

    // MARK: - Throttled Tag Reading

    private enum TagFetchOutcome: Sendable {
        case added(Track)
        case updated(Track)
        case failed(String)
    }

    private func fetchTagsConcurrently(
        items: [(entry: RemoteScanEntry, existing: Track?)],
        progressHandler: ScanProgressHandler?
    ) async -> [TagFetchOutcome] {
        guard !items.isEmpty else { return [] }

        var outcomes: [TagFetchOutcome] = []
        outcomes.reserveCapacity(items.count)

        var nextIndex = 0
        var completed = 0
        let total = items.count
        let progressStep = max(1, min(10, total / 20))
        let concurrencyLimit = maxConcurrentRequests
        let source = self.source
        let tagReader = self.tagReader
        let serverID = self.profile.id

        await withTaskGroup(of: TagFetchOutcome.self) { group in
            while nextIndex < min(concurrencyLimit, items.count) {
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask {
                    await Self.fetchSingleTrack(
                        entry: item.entry,
                        existing: item.existing,
                        serverID: serverID,
                        source: source,
                        tagReader: tagReader
                    )
                }
            }

            while let outcome = await group.next() {
                outcomes.append(outcome)
                completed += 1
                if completed % progressStep == 0 || completed == total {
                    progressHandler?(completed, total)
                }
                if nextIndex < items.count {
                    let item = items[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await Self.fetchSingleTrack(
                            entry: item.entry,
                            existing: item.existing,
                            serverID: serverID,
                            source: source,
                            tagReader: tagReader
                        )
                    }
                }
            }
        }

        return outcomes
    }

    private static func fetchSingleTrack(
        entry: RemoteScanEntry,
        existing: Track?,
        serverID: UUID,
        source: any RemoteScanSource,
        tagReader: any AudioTagReading
    ) async -> TagFetchOutcome {
        do {
            let metadata = try await tagReader.readTags(
                path: entry.path,
                fileSize: entry.size,
                readRange: { offset, length in
                    try await source.readRange(path: entry.path, offset: offset, length: length)
                }
            )
            let track = buildTrack(
                entry: entry,
                metadata: metadata,
                existing: existing,
                serverID: serverID
            )
            return existing == nil ? .added(track) : .updated(track)
        } catch {
            return .failed(entry.path)
        }
    }

    private static func buildTrack(
        entry: RemoteScanEntry,
        metadata: ScannedAudioMetadata,
        existing: Track?,
        serverID: UUID
    ) -> Track {
        let fileName = (entry.path as NSString).lastPathComponent
        let fallbackTitle = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension.uppercased()

        let resolvedTitle = metadata.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (resolvedTitle?.isEmpty == false ? resolvedTitle! : nil)
            ?? (fallbackTitle.isEmpty ? fileName : fallbackTitle)

        let resolvedArtist = metadata.artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistName = (resolvedArtist?.isEmpty == false ? resolvedArtist! : nil) ?? "Unknown Artist"

        let resolvedFormat = metadata.audioFormat?.trimmingCharacters(in: .whitespacesAndNewlines)
        let audioFormat = (resolvedFormat?.isEmpty == false ? resolvedFormat!.uppercased() : nil)
            ?? (ext.isEmpty ? "UNKNOWN" : ext)

        return Track(
            id: existing?.id ?? UUID(),
            serverID: serverID,
            albumID: existing?.albumID,
            artistID: existing?.artistID,
            title: title,
            artistName: artistName,
            albumArtistName: metadata.albumArtist,
            albumTitle: metadata.album,
            genre: metadata.genre,
            trackNumber: metadata.trackNumber,
            discNumber: metadata.discNumber,
            year: metadata.year,
            duration: metadata.duration ?? existing?.duration ?? 0,
            filePath: entry.path,
            fileSize: entry.size ?? 0,
            remoteETag: entry.etag,
            modifiedAt: entry.modifiedAt,
            audioFormat: audioFormat,
            bitrate: metadata.bitrate,
            sampleRate: metadata.sampleRate,
            bitDepth: metadata.bitDepth,
            channels: metadata.channels,
            replayGainTrackDB: metadata.replayGainTrackDB,
            replayGainAlbumDB: metadata.replayGainAlbumDB,
            artworkHash: metadata.artworkHash ?? existing?.artworkHash,
            hasEmbeddedLyrics: metadata.hasEmbeddedLyrics,
            sidecarLyricsPath: existing?.sidecarLyricsPath,
            isFavorite: existing?.isFavorite ?? false,
            playCount: existing?.playCount ?? 0,
            lastPlayedAt: existing?.lastPlayedAt,
            addedAt: existing?.addedAt ?? Date(),
            offlineCachedPath: existing?.offlineCachedPath,
            isOfflineAvailable: existing?.isOfflineAvailable ?? false
        )
    }
}

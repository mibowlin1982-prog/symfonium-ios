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

    func readTags(
        path: String,
        fileSize: Int64?,
        directoryEntries: [RemoteScanEntry],
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata

    /// Optional hook allowing implementations backed by `ArtworkCache` to cache same-folder cover art
    /// for CUE sheet albums (including non-standard filenames such as `front_scan.jpg` when no
    /// `cover.jpg` / `folder.jpg` exists).
    func cacheCueAlbumArtwork(
        albumTitle: String?,
        albumArtist: String?,
        parentDirectory: String,
        directoryEntries: [RemoteScanEntry],
        imagePath: String,
        imageFileSize: Int64?
    ) async -> String?
}

public extension AudioTagReading {
    func readTags(
        path: String,
        fileSize: Int64?,
        directoryEntries: [RemoteScanEntry],
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        try await readTags(path: path, fileSize: fileSize, readRange: readRange)
    }

    func cacheCueAlbumArtwork(
        albumTitle: String?,
        albumArtist: String?,
        parentDirectory: String,
        directoryEntries: [RemoteScanEntry],
        imagePath: String,
        imageFileSize: Int64?
    ) async -> String? {
        nil
    }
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

/// Callback invoked whenever a batch of newly scanned tracks/albums/artists has been flushed to SQLite.
public typealias ScanBatchHandler = @Sendable () async -> Void

/// Actor that incrementally scans a remote `ServerProfile` into `AppDatabase`,
/// enforcing Synology exclusion rules and protocol-specific concurrency caps.
public actor IncrementalLibraryScanner {
    private let profile: ServerProfile
    private let source: any RemoteScanSource
    private let database: AppDatabase
    private let tagReader: any AudioTagReading
    private let exclusionFilter: SynologyExclusionFilter
    private let onProgress: ScanProgressHandler?
    private let onBatchPersisted: ScanBatchHandler?

    /// Effective concurrency cap (`<= 4` for WebDAV/SMB, `<= 2` for FTP).
    public nonisolated let maxConcurrentRequests: Int

    public init(
        provider: any RemoteMediaProvider,
        database: AppDatabase,
        tagReader: any AudioTagReading = FilenameFallbackTagReader(),
        onProgress: ScanProgressHandler? = nil,
        onBatchPersisted: ScanBatchHandler? = nil
    ) {
        self.init(
            profile: provider.profile,
            source: RemoteMediaProviderScanAdapter(provider: provider),
            database: database,
            tagReader: tagReader,
            onProgress: onProgress,
            onBatchPersisted: onBatchPersisted
        )
    }

    public init(
        profile: ServerProfile,
        source: any RemoteScanSource,
        database: AppDatabase,
        tagReader: any AudioTagReading = FilenameFallbackTagReader(),
        onProgress: ScanProgressHandler? = nil,
        onBatchPersisted: ScanBatchHandler? = nil
    ) {
        self.profile = profile
        self.source = source
        self.database = database
        self.tagReader = tagReader
        self.onProgress = onProgress
        self.onBatchPersisted = onBatchPersisted
        self.exclusionFilter = SynologyExclusionFilter(excludedPatterns: profile.ignoredDirectoryPatterns)
        self.maxConcurrentRequests = min(
            max(1, profile.maxConcurrentConnections),
            profile.protocolType.defaultMaxConcurrentConnections
        )
    }

    /// Performs a pipelined incremental scan across all `profile.effectiveLibraryFolders`:
    /// 1. Interleaves directory traversal and header-only tag reading within `maxConcurrentRequests`.
    /// 2. Diffs `remote_etag` / `modified_at` + `file_size` against `AppDatabase`.
    /// 3. Flushes added/updated tracks & album/artist aggregates in live batches so playback can start immediately.
    /// 4. Prunes deleted tracks once traversal finishes.
    public func scan() async throws -> IncrementalScanResult {
        let start = Date()
        let folderRoots = profile.effectiveLibraryFolders.map {
            RemotePathUtilities.normalizePath($0.path)
        }
        var uniqueRoots: [String] = []
        for root in folderRoots where !uniqueRoots.contains(root) {
            uniqueRoots.append(root)
        }
        let rootSet = Set(uniqueRoots)

        // 1. Load existing tracks for this server indexed by composite (normalized filePath, cueTrackNumber).
        struct TrackKey: Hashable, Sendable {
            let path: String
            let cueTrackNumber: Int
        }

        let existingTracks: [Track] = try await database.dbWriter.read { db in
            try Track
                .filter(Column("server_id") == profile.id.uuidString)
                .fetchAll(db)
        }
        var existingByKey: [TrackKey: Track] = [:]
        existingByKey.reserveCapacity(existingTracks.count)
        for track in existingTracks {
            let key = TrackKey(
                path: RemotePathUtilities.normalizePath(track.filePath),
                cueTrackNumber: track.cueTrackNumber ?? 0
            )
            existingByKey[key] = track
        }

        // 2. Pipelined sliding-window directory discovery + tag fetching + incremental DB flushes.
        struct CueImageWork: Sendable {
            let cueEntry: RemoteScanEntry
            let cueSheet: CueSheet
            let imageEntry: RemoteScanEntry
            let cueTracks: [CueSheetTrack]
            let directoryEntries: [RemoteScanEntry]
            let existingByCueNumber: [Int: Track]
        }

        enum WorkOutcome: Sendable {
            case directory(path: String, entries: [RemoteScanEntry]?, cueSheets: [(RemoteScanEntry, CueSheet)], error: Error?)
            case track(TagFetchOutcome)
            case cueImage([TagFetchOutcome])
        }

        enum PendingItem: Sendable {
            case regular(entry: RemoteScanEntry, existing: Track?, directoryEntries: [RemoteScanEntry])
            case cue(CueImageWork)
        }

        var pendingDirs: [String] = uniqueRoots
        var pendingItems: [PendingItem] = []
        var discoveredKeys: Set<TrackKey> = []
        var failedPaths: [String] = []
        var lastRootError: Error?
        var succeededRoots = 0
        var skippedCount = 0
        var totalAdded = 0
        var totalUpdated = 0
        var fetchedCount = 0

        var pendingAdded: [Track] = []
        var pendingUpdated: [Track] = []
        var hasFlushedOnce = false
        var lastFlushAt = Date()
        var persistedAnyChange = false

        let concurrencyLimit = maxConcurrentRequests
        let source = self.source
        let tagReader = self.tagReader
        let serverID = self.profile.id
        let exclusionFilter = self.exclusionFilter

        onProgress?(0, nil)

        try await withThrowingTaskGroup(of: WorkOutcome.self) { group in
            var inFlight = 0

            func enqueueWork() {
                while inFlight < concurrencyLimit {
                    // Prefer queued tracks when available so first playable albums flush right away,
                    // while still keeping at least one worker exploring directories if pendingDirs is non-empty.
                    let shouldPickDir: Bool
                    if pendingDirs.isEmpty {
                        shouldPickDir = false
                    } else if pendingItems.isEmpty {
                        shouldPickDir = true
                    } else {
                        shouldPickDir = (pendingItems.count < concurrencyLimit) || (inFlight == 0)
                    }

                    if shouldPickDir {
                        let dirPath = pendingDirs.removeFirst()
                        inFlight += 1
                        group.addTask {
                            do {
                                let entries = try await source.listDirectory(path: dirPath)
                                let filtered = entries.filter {
                                    !exclusionFilter.shouldExclude(name: $0.name)
                                        && !exclusionFilter.shouldExclude(path: $0.path)
                                }
                                var parsedCues: [(RemoteScanEntry, CueSheet)] = []
                                for entry in filtered where !entry.isDirectory && exclusionFilter.isCueSheetFile(name: entry.name) {
                                    let maxCueBytes = 256 * 1024
                                    let readLen = Int(min(Int64(maxCueBytes), max(1, entry.size ?? Int64(maxCueBytes))))
                                    if let cueData = try? await source.readRange(path: entry.path, offset: 0, length: readLen) {
                                        let fallbackTitle = (entry.name as NSString).deletingPathExtension
                                        if let sheet = CueSheetParser.parse(data: cueData, fallbackAlbumTitle: fallbackTitle) {
                                            parsedCues.append((entry, sheet))
                                        }
                                    }
                                }
                                return .directory(path: dirPath, entries: filtered, cueSheets: parsedCues, error: nil)
                            } catch {
                                return .directory(path: dirPath, entries: nil, cueSheets: [], error: error)
                            }
                        }
                    } else if !pendingItems.isEmpty {
                        let item = pendingItems.removeFirst()
                        inFlight += 1
                        group.addTask {
                            switch item {
                            case .regular(let entry, let existing, let directoryEntries):
                                let outcome = await Self.fetchSingleTrack(
                                    entry: entry,
                                    existing: existing,
                                    directoryEntries: directoryEntries,
                                    serverID: serverID,
                                    source: source,
                                    tagReader: tagReader
                                )
                                return .track(outcome)
                            case .cue(let work):
                                let outcomes = await Self.fetchCueImageTracks(
                                    cueEntry: work.cueEntry,
                                    cueSheet: work.cueSheet,
                                    imageEntry: work.imageEntry,
                                    cueTracks: work.cueTracks,
                                    directoryEntries: work.directoryEntries,
                                    existingByCueNumber: work.existingByCueNumber,
                                    serverID: serverID,
                                    source: source,
                                    tagReader: tagReader
                                )
                                return .cueImage(outcomes)
                            }
                        }
                    } else {
                        break
                    }
                }
            }

            enqueueWork()

            while let outcome = try await group.next() {
                inFlight -= 1
                switch outcome {
                case .directory(let dirPath, let entries, let cueSheets, let error):
                    if let error {
                        if rootSet.contains(dirPath) {
                            lastRootError = error
                        }
                        failedPaths.append(dirPath)
                    } else if let entries {
                        if rootSet.contains(dirPath) {
                            succeededRoots += 1
                        }
                        let sidecarEntries = entries.filter { entry in
                            guard !entry.isDirectory else { return false }
                            let lower = entry.name.lowercased()
                            return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".png")
                        }

                        // Resolve CUE sheets first and suppress referenced whole-album image files
                        // so only the split virtual tracks appear in the library.
                        var suppressedImagePaths = Set<String>()
                        for (cueEntry, cueSheet) in cueSheets {
                            var tracksByImagePath: [String: (image: RemoteScanEntry, tracks: [CueSheetTrack])] = [:]
                            for cueTrack in cueSheet.tracks {
                                guard let resolvedImage = CueSheetParser.resolveImageEntry(
                                    referencedFileName: cueTrack.referencedFileName,
                                    in: entries,
                                    allowedExtensions: exclusionFilter.allowedExtensions
                                ) else {
                                    continue
                                }
                                suppressedImagePaths.insert(resolvedImage.path)
                                var bucket = tracksByImagePath[resolvedImage.path] ?? (image: resolvedImage, tracks: [])
                                bucket.tracks.append(cueTrack)
                                tracksByImagePath[resolvedImage.path] = bucket
                            }

                            for (imagePath, bucket) in tracksByImagePath {
                                var existingByCueNumber: [Int: Track] = [:]
                                var allUnchanged = true
                                for cueTrack in bucket.tracks {
                                    let key = TrackKey(path: imagePath, cueTrackNumber: cueTrack.trackNumber)
                                    guard discoveredKeys.insert(key).inserted else { continue }
                                    if let existing = existingByKey[key] {
                                        existingByCueNumber[cueTrack.trackNumber] = existing
                                        let syntheticRemote = RemoteScanEntry(
                                            name: bucket.image.name,
                                            path: imagePath,
                                            isDirectory: false,
                                            size: bucket.image.size,
                                            modifiedAt: cueEntry.modifiedAt ?? bucket.image.modifiedAt,
                                            etag: cueEntry.etag ?? bucket.image.etag
                                        )
                                        if !Self.isUnchanged(existing: existing, remote: syntheticRemote) {
                                            allUnchanged = false
                                        }
                                    } else {
                                        allUnchanged = false
                                    }
                                }

                                if allUnchanged && existingByCueNumber.count == bucket.tracks.count {
                                    skippedCount += bucket.tracks.count
                                } else {
                                    pendingItems.append(.cue(CueImageWork(
                                        cueEntry: cueEntry,
                                        cueSheet: cueSheet,
                                        imageEntry: bucket.image,
                                        cueTracks: bucket.tracks,
                                        directoryEntries: sidecarEntries,
                                        existingByCueNumber: existingByCueNumber
                                    )))
                                }
                            }
                        }

                        for entry in entries {
                            if entry.isDirectory {
                                pendingDirs.append(entry.path)
                            } else if exclusionFilter.isSupportedAudioFile(name: entry.name) {
                                // Hide any image file referenced by a parsed `.cue` sheet in this folder.
                                guard !suppressedImagePaths.contains(entry.path) else {
                                    continue
                                }
                                let key = TrackKey(path: entry.path, cueTrackNumber: 0)
                                if discoveredKeys.insert(key).inserted {
                                    if let existing = existingByKey[key] {
                                        if Self.isUnchanged(existing: existing, remote: entry) {
                                            skippedCount += 1
                                        } else {
                                            pendingItems.append(.regular(
                                                entry: entry,
                                                existing: existing,
                                                directoryEntries: sidecarEntries
                                            ))
                                        }
                                    } else {
                                        pendingItems.append(.regular(
                                            entry: entry,
                                            existing: nil,
                                            directoryEntries: sidecarEntries
                                        ))
                                    }
                                }
                            }
                        }
                    }

                case .track(let fetchOutcome):
                    fetchedCount += 1
                    switch fetchOutcome {
                    case .added(let track):
                        totalAdded += 1
                        pendingAdded.append(track)
                    case .updated(let track):
                        totalUpdated += 1
                        pendingUpdated.append(track)
                    case .failed(let path):
                        failedPaths.append(path)
                    }
                    let knownTotal = pendingDirs.isEmpty ? (fetchedCount + pendingItems.count) : nil
                    onProgress?(fetchedCount, knownTotal)

                case .cueImage(let outcomes):
                    for fetchOutcome in outcomes {
                        fetchedCount += 1
                        switch fetchOutcome {
                        case .added(let track):
                            totalAdded += 1
                            pendingAdded.append(track)
                        case .updated(let track):
                            totalUpdated += 1
                            pendingUpdated.append(track)
                        case .failed(let path):
                            failedPaths.append(path)
                        }
                    }
                    let knownTotal = pendingDirs.isEmpty ? (fetchedCount + pendingItems.count) : nil
                    onProgress?(fetchedCount, knownTotal)
                }

                // Refill workers immediately before flushing DB so I/O stays saturated.
                enqueueWork()

                let bufferedCount = pendingAdded.count + pendingUpdated.count
                let threshold = hasFlushedOnce ? 16 : 4
                let elapsed = Date().timeIntervalSince(lastFlushAt)
                if bufferedCount > 0 && (bufferedCount >= threshold || elapsed >= 1.5) {
                    let addedSnapshot = pendingAdded
                    let updatedSnapshot = pendingUpdated
                    pendingAdded.removeAll(keepingCapacity: true)
                    pendingUpdated.removeAll(keepingCapacity: true)
                    try await flushTracks(added: addedSnapshot, updated: updatedSnapshot)
                    hasFlushedOnce = true
                    lastFlushAt = Date()
                    persistedAnyChange = true
                }
            }
        }

        // If every configured root failed, surface the error to caller.
        if succeededRoots == 0, let lastRootError {
            throw lastRootError
        }

        // 3. Flush any remaining added/updated tracks.
        if !pendingAdded.isEmpty || !pendingUpdated.isEmpty {
            let addedSnapshot = pendingAdded
            let updatedSnapshot = pendingUpdated
            pendingAdded.removeAll(keepingCapacity: true)
            pendingUpdated.removeAll(keepingCapacity: true)
            try await flushTracks(added: addedSnapshot, updated: updatedSnapshot)
            persistedAnyChange = true
        }

        // 4. Identify and remove deleted tracks (including previously standalone whole-image tracks
        //    that are now superseded by CUE virtual tracks!).
        let deletedTracks = existingByKey.compactMap { key, existing in
            discoveredKeys.contains(key) ? nil : existing
        }

        if !deletedTracks.isEmpty {
            try await database.dbWriter.write { db in
                for track in deletedTracks {
                    try track.delete(db)
                }
                try Self.rebuildAlbumsAndArtists(in: db)
            }
            persistedAnyChange = true
            if let onBatchPersisted {
                await onBatchPersisted()
            }
        } else if !persistedAnyChange && fetchedCount > 0 {
            onProgress?(fetchedCount, fetchedCount)
        }

        onProgress?(fetchedCount, fetchedCount)

        return IncrementalScanResult(
            addedCount: totalAdded,
            updatedCount: totalUpdated,
            skippedCount: skippedCount,
            deletedCount: deletedTracks.count,
            failedPaths: failedPaths,
            duration: Date().timeIntervalSince(start)
        )
    }

    private func flushTracks(added: [Track], updated: [Track]) async throws {
        try await database.dbWriter.write { db in
            for track in added {
                try track.insert(db)
            }
            for track in updated {
                try track.update(db)
            }
            try Self.rebuildAlbumsAndArtists(in: db)
        }
        if let onBatchPersisted {
            await onBatchPersisted()
        }
    }

    // MARK: - Album & Artist Aggregation

    /// Recomputes `artists` and `albums` rows from all indexed `tracks` and updates foreign keys
    /// (`artist_id`, `album_id`, `artwork_hash`), preserving existing album/artist IDs whenever possible.
    ///
    /// Compilation albums (multiple distinct artists sharing the same album title in the same album
    /// folder / `CD1`–`CD2` subfolders, or tagged with a compilation album artist such as
    /// `Various Artists` / `合輯`) are merged into a single `Album` row while keeping each track's
    /// individual `artist_id` intact.
    public static func rebuildAlbumsAndArtists(in db: Database) throws {
        let allTracks = try Track.fetchAll(db)
        let existingArtists = try Artist.fetchAll(db)
        let existingAlbums = try Album.fetchAll(db)

        var artistIDByKey: [String: UUID] = [:]
        for artist in existingArtists {
            let key = normalizeGroupKey(artist.name)
            artistIDByKey[key] = artist.id
        }

        var existingAlbumByGroupKey: [String: Album] = [:]
        for album in existingAlbums {
            let key = albumGroupKey(title: album.title, albumArtist: album.albumArtist)
            existingAlbumByGroupKey[key] = album
        }

        struct PreparedTrack {
            let track: Track
            let albumDisplay: String
            let titleKey: String
            let explicitAlbumArtist: String?
            let artistDisplay: String
            let trackArtistDisplay: String
            let artistKey: String
            let trackArtistKey: String
            let canonicalFolder: String
            let isCompilationArtist: Bool
            let artHash: String
        }

        let prepared: [PreparedTrack] = allTracks.map { track in
            let explicitAlbumArtist = normalizedNonEmpty(track.albumArtistName)
            let trackArtistDisplay = normalizedNonEmpty(track.artistName) ?? explicitAlbumArtist ?? "Unknown Artist"
            let artistDisplay = explicitAlbumArtist ?? trackArtistDisplay
            let albumDisplay = normalizedNonEmpty(track.albumTitle) ?? inferredAlbumTitle(from: track.filePath)
            let titleKey = normalizeGroupKey(albumDisplay)
            let artistKey = normalizeGroupKey(artistDisplay)
            let trackArtistKey = normalizeGroupKey(trackArtistDisplay)
            let canonicalFolder = canonicalAlbumFolder(for: track.filePath)
            let isCompArtist = explicitAlbumArtist.map { isCompilationArtistName($0) } ?? false
            let artHash = normalizedNonEmpty(track.artworkHash)
                ?? ArtworkCache.albumHash(albumTitle: albumDisplay, albumArtist: artistDisplay)
            return PreparedTrack(
                track: track,
                albumDisplay: albumDisplay,
                titleKey: titleKey,
                explicitAlbumArtist: explicitAlbumArtist,
                artistDisplay: artistDisplay,
                trackArtistDisplay: trackArtistDisplay,
                artistKey: artistKey,
                trackArtistKey: trackArtistKey,
                canonicalFolder: canonicalFolder,
                isCompilationArtist: isCompArtist,
                artHash: artHash
            )
        }

        // Partition indices by normalized album title and union tracks that belong to the same album.
        var parent = Array(0..<prepared.count)
        func find(_ x: Int) -> Int {
            var root = x
            while parent[root] != root {
                root = parent[root]
            }
            var cur = x
            while parent[cur] != root {
                let next = parent[cur]
                parent[cur] = root
                cur = next
            }
            return root
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb {
                parent[rb] = ra
            }
        }

        var indicesByTitle: [String: [Int]] = [:]
        for idx in prepared.indices {
            indicesByTitle[prepared[idx].titleKey, default: []].append(idx)
        }

        for (titleKey, indices) in indicesByTitle where indices.count > 1 {
            let isSelfTitledOrGeneric = isGenericOrSelfTitledAlbumTitle(titleKey)

            // 1. Same normalized effective artist (handles multi-folder identical albums by same artist).
            var firstByArtist: [String: Int] = [:]
            // 2. Same canonical folder (handles compilation folders and CD1/CD2 subfolders),
            //    NEVER merging generic/self-titled albums (e.g. "同名專輯") across different artists,
            //    and never merging tracks that explicitly declare different non-compilation albumArtists.
            var firstByFolder: [String: Int] = [:]
            // 3. Explicit compilation album artist ("Various Artists", "合輯", etc.).
            var firstCompilationIndex: Int?

            for idx in indices {
                let item = prepared[idx]
                if let other = firstByArtist[item.artistKey] {
                    union(other, idx)
                } else {
                    firstByArtist[item.artistKey] = idx
                }

                if item.isCompilationArtist {
                    if let other = firstCompilationIndex {
                        union(other, idx)
                    } else {
                        firstCompilationIndex = idx
                    }
                } else if !isSelfTitledOrGeneric, !item.canonicalFolder.isEmpty {
                    if let other = firstByFolder[item.canonicalFolder] {
                        let otherItem = prepared[other]
                        let hasConflictingExplicitAlbumArtists: Bool = {
                            guard let a = otherItem.explicitAlbumArtist,
                                  let b = item.explicitAlbumArtist,
                                  !otherItem.isCompilationArtist,
                                  !item.isCompilationArtist else {
                                return false
                            }
                            return normalizeGroupKey(a) != normalizeGroupKey(b)
                        }()
                        if !hasConflictingExplicitAlbumArtists {
                            union(other, idx)
                        }
                    } else {
                        firstByFolder[item.canonicalFolder] = idx
                    }
                }
            }
        }

        // Collect merged album clusters.
        var clusters: [Int: [Int]] = [:]
        for idx in prepared.indices {
            clusters[find(idx), default: []].append(idx)
        }

        struct ArtistAgg {
            var id: UUID
            var name: String
            var isAlbumArtist: Bool
            var albumKeys: Set<UUID>
            var trackCount: Int
            var artworkHash: String?
        }

        struct AlbumAgg {
            var id: UUID
            var title: String
            var albumArtist: String
            var artistID: UUID?
            var year: Int?
            var genre: String?
            var trackCount: Int
            var totalDuration: TimeInterval
            var artworkHash: String?
            var addedAt: Date
        }

        let cachesArtworkDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Artwork", isDirectory: true)

        func hasCachedArtworkFile(_ hash: String?) -> Bool {
            guard let hash, !hash.isEmpty, let dir = cachesArtworkDir else { return false }
            return FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(hash)_300.jpg").path)
        }

        var artistAggs: [String: ArtistAgg] = [:]
        var albumAggs: [UUID: AlbumAgg] = [:]
        var claimedAlbumIDs: Set<UUID> = []
        var trackLinks: [(trackID: String, albumID: UUID, artistID: UUID, artworkHash: String)] = []

        for memberIndices in clusters.values {
            let members = memberIndices.map { prepared[$0] }
            guard let first = members.first else { continue }

            let distinctExplicitAlbumArtists = Set(members.compactMap { $0.explicitAlbumArtist.map(normalizeGroupKey) })
            let allHaveSameExplicitAlbumArtist = members.allSatisfy { $0.explicitAlbumArtist != nil }
                && distinctExplicitAlbumArtists.count == 1
            let distinctTrackArtists = Set(members.map { $0.trackArtistKey })
            let isMergedCompilation = distinctTrackArtists.count > 1 && !allHaveSameExplicitAlbumArtist

            let resolvedAlbumArtist: String
            if allHaveSameExplicitAlbumArtist,
               let shared = members.compactMap(\.explicitAlbumArtist).first {
                resolvedAlbumArtist = shared
            } else if isMergedCompilation {
                resolvedAlbumArtist = "合輯"
            } else {
                resolvedAlbumArtist = first.artistDisplay
            }

            let resolvedAlbumArtistKey = normalizeGroupKey(resolvedAlbumArtist)
            let isAlbumArtistVirtual = isMergedCompilation || isCompilationArtistName(resolvedAlbumArtist)

            // Resolve album artist ID (keep nil for virtual compilation "合輯" so it doesn't clutter Artists tab).
            let albumArtistID: UUID?
            if isAlbumArtistVirtual {
                albumArtistID = nil
            } else {
                let id = artistIDByKey[resolvedAlbumArtistKey] ?? UUID()
                artistIDByKey[resolvedAlbumArtistKey] = id
                albumArtistID = id
            }

            // Preserve an existing Album ID ONLY when the (title, artist) group key matches and
            // has not already been claimed by another cluster (prevents distinct artists' "同名專輯"
            // from collapsing into a single UUID).
            let exactGroupKey = albumGroupKey(title: first.albumDisplay, albumArtist: resolvedAlbumArtist)
            let candidateExisting: Album? = {
                if let exact = existingAlbumByGroupKey[exactGroupKey], !claimedAlbumIDs.contains(exact.id) {
                    return exact
                }
                for member in members {
                    let memberKey = albumGroupKey(title: member.albumDisplay, albumArtist: member.artistDisplay)
                    if let match = existingAlbumByGroupKey[memberKey], !claimedAlbumIDs.contains(match.id) {
                        return match
                    }
                }
                return nil
            }()

            let albumID = candidateExisting?.id ?? UUID()
            claimedAlbumIDs.insert(albumID)

            // Prefer canonical artist+album hash for standalone albums so any previously collided
            // self-titled tracks immediately decouple to their own cover art hash.
            let canonicalHash = ArtworkCache.albumHash(albumTitle: first.albumDisplay, albumArtist: resolvedAlbumArtist)
            let preferredArtHash: String?
            if isMergedCompilation {
                let candidateHashes = members.map(\.artHash)
                preferredArtHash = candidateHashes.first(where: { hasCachedArtworkFile($0) })
                    ?? (hasCachedArtworkFile(candidateExisting?.artworkHash) ? candidateExisting?.artworkHash : nil)
                    ?? candidateHashes.first
                    ?? canonicalHash
            } else {
                preferredArtHash = canonicalHash
            }

            var albumAgg = AlbumAgg(
                id: albumID,
                title: first.albumDisplay,
                albumArtist: resolvedAlbumArtist,
                artistID: albumArtistID,
                year: candidateExisting?.year,
                genre: candidateExisting?.genre,
                trackCount: 0,
                totalDuration: 0,
                artworkHash: preferredArtHash,
                addedAt: candidateExisting?.addedAt ?? first.track.addedAt
            )

            for item in members {
                albumAgg.trackCount += 1
                albumAgg.totalDuration += max(0, item.track.duration)
                if albumAgg.year == nil { albumAgg.year = item.track.year }
                if albumAgg.genre == nil { albumAgg.genre = normalizedNonEmpty(item.track.genre) }
                if item.track.addedAt < albumAgg.addedAt { albumAgg.addedAt = item.track.addedAt }

                // Register the album artist when non-virtual.
                if let albumArtistID {
                    var aAgg = artistAggs[resolvedAlbumArtistKey] ?? ArtistAgg(
                        id: albumArtistID,
                        name: resolvedAlbumArtist,
                        isAlbumArtist: true,
                        albumKeys: [],
                        trackCount: 0,
                        artworkHash: albumAgg.artworkHash ?? item.artHash
                    )
                    aAgg.albumKeys.insert(albumID)
                    aAgg.isAlbumArtist = true
                    if aAgg.artworkHash == nil { aAgg.artworkHash = albumAgg.artworkHash ?? item.artHash }
                    if resolvedAlbumArtistKey == item.trackArtistKey {
                        aAgg.trackCount += 1
                    }
                    artistAggs[resolvedAlbumArtistKey] = aAgg
                }

                // Always link each track to its own performer artist.
                let trackArtistID = artistIDByKey[item.trackArtistKey] ?? UUID()
                artistIDByKey[item.trackArtistKey] = trackArtistID
                if albumArtistID == nil || item.trackArtistKey != resolvedAlbumArtistKey {
                    var tAgg = artistAggs[item.trackArtistKey] ?? ArtistAgg(
                        id: trackArtistID,
                        name: item.trackArtistDisplay,
                        isAlbumArtist: false,
                        albumKeys: [],
                        trackCount: 0,
                        artworkHash: item.artHash
                    )
                    tAgg.albumKeys.insert(albumID)
                    tAgg.trackCount += 1
                    if tAgg.artworkHash == nil { tAgg.artworkHash = item.artHash }
                    artistAggs[item.trackArtistKey] = tAgg
                }

                trackLinks.append((
                    trackID: item.track.id.uuidString,
                    albumID: albumID,
                    artistID: trackArtistID,
                    artworkHash: albumAgg.artworkHash ?? item.artHash
                ))
            }

            albumAggs[albumID] = albumAgg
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

    private static func isCompilationArtistName(_ raw: String) -> Bool {
        let key = normalizeGroupKey(raw)
        switch key {
        case "various artists", "various", "va", "合輯", "合辑", "群星", "オムニバス", "omnibus", "soundtrack", "ost":
            return true
        default:
            return false
        }
    }

    private static func isGenericOrSelfTitledAlbumTitle(_ titleKey: String) -> Bool {
        switch titleKey {
        case "同名專輯", "同名专辑", "首張同名專輯", "首张同名专辑", "首張同名創作專輯",
             "同名ep", "self-titled", "greatest hits", "best", "best of",
             "singles", "single", "ep", "collection", "unplugged", "live":
            return true
        default:
            return titleKey.contains("同名專輯") || titleKey.contains("同名专辑")
        }
    }

    private static func canonicalAlbumFolder(for filePath: String) -> String {
        var dir = (filePath as NSString).deletingLastPathComponent
        let lastComponent = (dir as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let discPrefixes = ["cd", "disc", "disk"]
        for prefix in discPrefixes {
            if lastComponent.hasPrefix(prefix) {
                let suffix = lastComponent.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !suffix.isEmpty && suffix.allSatisfy(\.isNumber) {
                    dir = (dir as NSString).deletingLastPathComponent
                    break
                }
            }
        }
        return normalizeGroupKey(dir)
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

    private static func fetchCueImageTracks(
        cueEntry: RemoteScanEntry,
        cueSheet: CueSheet,
        imageEntry: RemoteScanEntry,
        cueTracks: [CueSheetTrack],
        directoryEntries: [RemoteScanEntry],
        existingByCueNumber: [Int: Track],
        serverID: UUID,
        source: any RemoteScanSource,
        tagReader: any AudioTagReading
    ) async -> [TagFetchOutcome] {
        // Read audio properties from the referenced image file header once for all virtual tracks.
        let baseMeta = (try? await tagReader.readTags(
            path: imageEntry.path,
            fileSize: imageEntry.size,
            directoryEntries: directoryEntries,
            readRange: { offset, length in
                try await source.readRange(path: imageEntry.path, offset: offset, length: length)
            }
        )) ?? ScannedAudioMetadata(audioFormat: (imageEntry.name as NSString).pathExtension.uppercased())

        let parentDir = RemotePathUtilities.normalizePath((imageEntry.path as NSString).deletingLastPathComponent)
        let folderName = (parentDir as NSString).lastPathComponent
        let resolvedAlbum = normalizedNonEmpty(cueSheet.title)
            ?? normalizedNonEmpty(baseMeta.album)
            ?? (folderName.isEmpty || folderName == "/" ? "Single" : folderName)
        let resolvedAlbumArtist = normalizedNonEmpty(cueSheet.performer)
            ?? normalizedNonEmpty(baseMeta.albumArtist)
            ?? normalizedNonEmpty(baseMeta.artist)
            ?? "Unknown Artist"
        let resolvedFormat = normalizedNonEmpty(baseMeta.audioFormat)?.uppercased()
            ?? (imageEntry.name as NSString).pathExtension.uppercased()
        let totalImageDuration = baseMeta.duration ?? 0

        // Cache same-folder artwork for CUE albums (even if folder name includes "[FLAC]" or "Artist - ").
        let cueArtworkHash = await tagReader.cacheCueAlbumArtwork(
            albumTitle: resolvedAlbum,
            albumArtist: resolvedAlbumArtist,
            parentDirectory: parentDir,
            directoryEntries: directoryEntries,
            imagePath: imageEntry.path,
            imageFileSize: imageEntry.size
        )
        let canonicalArtworkHash = ArtworkCache.albumHash(albumTitle: resolvedAlbum, albumArtist: resolvedAlbumArtist)
        let effectiveArtworkHash = cueArtworkHash ?? baseMeta.artworkHash ?? canonicalArtworkHash

        let effectiveETag = cueEntry.etag ?? imageEntry.etag
        let effectiveModified = cueEntry.modifiedAt ?? imageEntry.modifiedAt

        return cueTracks.map { cueTrack in
            let existing = existingByCueNumber[cueTrack.trackNumber]
            let resolvedArtist = normalizedNonEmpty(cueTrack.performer)
                ?? normalizedNonEmpty(cueSheet.performer)
                ?? normalizedNonEmpty(baseMeta.artist)
                ?? "Unknown Artist"
            let duration: TimeInterval
            if let explicitDuration = cueTrack.duration, explicitDuration > 0 {
                duration = explicitDuration
            } else if totalImageDuration > cueTrack.startTime {
                duration = totalImageDuration - cueTrack.startTime
            } else {
                duration = existing?.duration ?? 0
            }

            let track = Track(
                id: existing?.id ?? UUID(),
                serverID: serverID,
                albumID: existing?.albumID,
                artistID: existing?.artistID,
                title: cueTrack.title,
                artistName: resolvedArtist,
                albumArtistName: resolvedAlbumArtist,
                albumTitle: resolvedAlbum,
                genre: normalizedNonEmpty(cueSheet.genre) ?? normalizedNonEmpty(baseMeta.genre),
                trackNumber: cueTrack.trackNumber,
                discNumber: baseMeta.discNumber ?? 1,
                year: cueSheet.year ?? baseMeta.year,
                duration: duration,
                filePath: imageEntry.path,
                fileSize: imageEntry.size ?? 0,
                remoteETag: effectiveETag,
                modifiedAt: effectiveModified,
                audioFormat: resolvedFormat.isEmpty ? "UNKNOWN" : resolvedFormat,
                bitrate: baseMeta.bitrate,
                sampleRate: baseMeta.sampleRate,
                bitDepth: baseMeta.bitDepth,
                channels: baseMeta.channels,
                replayGainTrackDB: baseMeta.replayGainTrackDB,
                replayGainAlbumDB: baseMeta.replayGainAlbumDB,
                artworkHash: effectiveArtworkHash,
                hasEmbeddedLyrics: false,
                sidecarLyricsPath: existing?.sidecarLyricsPath,
                isFavorite: existing?.isFavorite ?? false,
                playCount: existing?.playCount ?? 0,
                lastPlayedAt: existing?.lastPlayedAt,
                addedAt: existing?.addedAt ?? Date(),
                cueSheetPath: cueEntry.path,
                cueTrackNumber: cueTrack.trackNumber,
                cueStartTime: cueTrack.startTime,
                cueEndTime: cueTrack.endTime,
                offlineCachedPath: existing?.offlineCachedPath,
                isOfflineAvailable: existing?.isOfflineAvailable ?? false
            )
            return existing == nil ? .added(track) : .updated(track)
        }
    }

    private static func fetchSingleTrack(
        entry: RemoteScanEntry,
        existing: Track?,
        directoryEntries: [RemoteScanEntry] = [],
        serverID: UUID,
        source: any RemoteScanSource,
        tagReader: any AudioTagReading
    ) async -> TagFetchOutcome {
        do {
            let metadata = try await tagReader.readTags(
                path: entry.path,
                fileSize: entry.size,
                directoryEntries: directoryEntries,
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

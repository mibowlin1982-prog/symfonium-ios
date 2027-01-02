import Foundation
import GRDB

/// Central GRDB.swift database coordinator for the Olein-style iOS player.
/// Supports WAL-mode `DatabasePool` on device and in-memory `DatabaseQueue` for tests.
public final class AppDatabase: Sendable {
    public let dbWriter: any DatabaseWriter

    public init(_ dbWriter: any DatabaseWriter) throws {
        self.dbWriter = dbWriter
        try Self.migrator.migrate(dbWriter)
    }

    /// Opens or creates an on-disk WAL-mode SQLite database at `path`.
    public static func makeOnDisk(at path: String) throws -> AppDatabase {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var config = Configuration()
        config.foreignKeysEnabled = true
        let dbPool = try DatabasePool(path: path, configuration: config)
        return try AppDatabase(dbPool)
    }

    /// Creates an isolated in-memory SQLite database for unit tests.
    public static func makeInMemory() throws -> AppDatabase {
        var config = Configuration()
        config.foreignKeysEnabled = true
        let dbQueue = try DatabaseQueue(configuration: config)
        return try AppDatabase(dbQueue)
    }

    // MARK: - Migrations

    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        #if DEBUG
        migrator.eraseDatabaseOnSchemaChange = true
        #endif

        migrator.registerMigration("v1_initial") { db in
            try createServerProfilesTable(in: db)
            try createArtistsTable(in: db)
            try createAlbumsTable(in: db)
            try createTracksTable(in: db)
            try createPlaylistsTable(in: db)
            try createPlaylistTracksTable(in: db)
            try createSmartPlaylistsTable(in: db)
            try createPlayHistoryTable(in: db)
            try createTracksFTS5(in: db)
        }

        migrator.registerMigration("v2_library_folders_and_tls") { db in
            try db.alter(table: "server_profiles") { t in
                t.add(column: "library_folders_json", .text).notNull().defaults(to: "[]")
                t.add(column: "allow_self_signed_for_host", .boolean).notNull().defaults(to: false)
            }
        }

        // Backward-compatible migration: deduplicate playlist_tracks preserving order,
        // enforce uniqueness per (playlist_id, track_id), and resync playlist counts/durations.
        migrator.registerMigration("v3_playlist_tracks_unique_index") { db in
            try db.execute(sql: """
                DELETE FROM playlist_tracks
                WHERE EXISTS (
                    SELECT 1 FROM playlist_tracks AS earlier
                    WHERE earlier.playlist_id = playlist_tracks.playlist_id
                      AND earlier.track_id = playlist_tracks.track_id
                      AND (
                          earlier.position < playlist_tracks.position
                          OR (earlier.position = playlist_tracks.position AND earlier.rowid < playlist_tracks.rowid)
                      )
                )
                """)
            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_playlist_tracks_unique
                ON playlist_tracks (playlist_id, track_id)
                """)
            try db.execute(sql: """
                UPDATE playlists
                SET track_count = (
                        SELECT COUNT(t.id)
                        FROM playlist_tracks pt
                        JOIN tracks t ON t.id = pt.track_id
                        WHERE pt.playlist_id = playlists.id
                    ),
                    total_duration = (
                        SELECT COALESCE(SUM(t.duration), 0)
                        FROM playlist_tracks pt
                        JOIN tracks t ON t.id = pt.track_id
                        WHERE pt.playlist_id = playlists.id
                    )
                """)
        }

        // Support CUE sheet virtual tracks referencing a shared image file (FLAC/WAV/APE).
        migrator.registerMigration("v4_cue_sheet_support") { db in
            try db.alter(table: "tracks") { t in
                t.add(column: "cue_sheet_path", .text)
                t.add(column: "cue_track_number", .integer)
                t.add(column: "cue_start_time", .double)
                t.add(column: "cue_end_time", .double)
            }
            try db.execute(sql: "DROP INDEX IF EXISTS idx_tracks_server_path")
            try db.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_tracks_server_path_cue
                ON tracks (server_id, file_path, COALESCE(cue_track_number, 0))
                """)
        }

        return migrator
    }

    // MARK: - Playlists CRUD

    /// Fetches all user-curated playlists ordered by most recently updated, then name.
    /// Live track count and total duration are computed via `LEFT JOIN` so orphaned entries never skew totals.
    public func fetchAllPlaylists() async throws -> [Playlist] {
        try await dbWriter.read { db in
            let sql = """
                SELECT
                    p.id,
                    p.name,
                    p.description,
                    COUNT(t.id) AS track_count,
                    COALESCE(SUM(t.duration), 0) AS total_duration,
                    p.created_at,
                    p.updated_at
                FROM playlists p
                LEFT JOIN playlist_tracks pt ON pt.playlist_id = p.id
                LEFT JOIN tracks t ON t.id = pt.track_id
                GROUP BY p.id
                ORDER BY p.updated_at DESC, p.name COLLATE NOCASE ASC
                """
            return try Playlist.fetchAll(db, sql: sql)
        }
    }

    /// Fetches a single playlist with live track count and total duration, or `nil` if not found.
    public func fetchPlaylist(id: UUID) async throws -> Playlist? {
        try await dbWriter.read { db in
            Self.fetchPlaylistSync(id: id, in: db)
        }
    }

    /// Fetches all tracks belonging to `playlistID` in their saved `position` order.
    public func fetchTracks(inPlaylist playlistID: UUID) async throws -> [Track] {
        try await dbWriter.read { db in
            let sql = """
                SELECT tracks.*
                FROM tracks
                JOIN playlist_tracks pt ON pt.track_id = tracks.id
                WHERE pt.playlist_id = ?
                ORDER BY pt.position ASC, pt.added_at ASC
                """
            return try Track.fetchAll(db, sql: sql, arguments: [playlistID.uuidString])
        }
    }

    /// Returns the set of playlist IDs that already contain `trackID`.
    public func playlistIDs(containingTrack trackID: UUID) async throws -> Set<UUID> {
        try await dbWriter.read { db in
            let rawIDs = try String.fetchAll(
                db,
                sql: "SELECT DISTINCT playlist_id FROM playlist_tracks WHERE track_id = ?",
                arguments: [trackID.uuidString]
            )
            return Set(rawIDs.compactMap(UUID.init(uuidString:)))
        }
    }

    /// Creates a new persistent playlist and optionally inserts initial `trackIDs` in order (deduplicated).
    @discardableResult
    public func createPlaylist(
        name: String,
        description: String? = nil,
        trackIDs: [UUID] = []
    ) async throws -> Playlist {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw PlaylistError.emptyName
        }
        let cleanedDescription = description.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let now = Date()
        let playlist = Playlist(
            name: trimmedName,
            description: cleanedDescription,
            trackCount: 0,
            totalDuration: 0,
            createdAt: now,
            updatedAt: now
        )

        return try await dbWriter.write { db in
            try playlist.insert(db)
            if !trackIDs.isEmpty {
                _ = try Self.insertTracksSync(
                    trackIDs: trackIDs,
                    intoPlaylist: playlist.id,
                    timestamp: now,
                    in: db
                )
            }
            return Self.fetchPlaylistSync(id: playlist.id, in: db) ?? playlist
        }
    }

    /// Renames an existing playlist while preserving its description.
    public func renamePlaylist(id: UUID, name: String) async throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw PlaylistError.emptyName
        }
        let now = Date()
        try await dbWriter.write { db in
            let exists = try Bool.fetchOne(
                db,
                sql: "SELECT COUNT(*) > 0 FROM playlists WHERE id = ?",
                arguments: [id.uuidString]
            ) ?? false
            guard exists else {
                throw PlaylistError.playlistNotFound(id)
            }
            try db.execute(
                sql: "UPDATE playlists SET name = ?, updated_at = ? WHERE id = ?",
                arguments: [trimmedName, now, id.uuidString]
            )
        }
    }

    /// Updates both name and description of an existing playlist and returns the refreshed record.
    @discardableResult
    public func updatePlaylist(id: UUID, name: String, description: String?) async throws -> Playlist {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw PlaylistError.emptyName
        }
        let cleanedDescription = description.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let now = Date()
        return try await dbWriter.write { db in
            let exists = try Bool.fetchOne(
                db,
                sql: "SELECT COUNT(*) > 0 FROM playlists WHERE id = ?",
                arguments: [id.uuidString]
            ) ?? false
            guard exists else {
                throw PlaylistError.playlistNotFound(id)
            }
            try db.execute(
                sql: "UPDATE playlists SET name = ?, description = ?, updated_at = ? WHERE id = ?",
                arguments: [trimmedName, cleanedDescription, now, id.uuidString]
            )
            guard let updated = Self.fetchPlaylistSync(id: id, in: db) else {
                throw PlaylistError.playlistNotFound(id)
            }
            return updated
        }
    }

    /// Deletes a playlist and cascades deletion of its `playlist_tracks` entries.
    public func deletePlaylist(id: UUID) async throws {
        try await dbWriter.write { db in
            try db.execute(
                sql: "DELETE FROM playlists WHERE id = ?",
                arguments: [id.uuidString]
            )
        }
    }

    /// Appends `trackID` to `playlistID` if not already present.
    /// Returns `true` if newly inserted, or `false` if skipped as a duplicate or missing track.
    @discardableResult
    public func addTrack(trackID: UUID, toPlaylist playlistID: UUID) async throws -> Bool {
        let added = try await addTracks(trackIDs: [trackID], toPlaylist: playlistID)
        return added > 0
    }

    /// Batch-appends `trackIDs` to `playlistID` in order, skipping duplicates and nonexistent track IDs.
    /// Returns the number of newly inserted tracks.
    @discardableResult
    public func addTracks(trackIDs: [UUID], toPlaylist playlistID: UUID) async throws -> Int {
        let now = Date()
        return try await dbWriter.write { db in
            let exists = try Bool.fetchOne(
                db,
                sql: "SELECT COUNT(*) > 0 FROM playlists WHERE id = ?",
                arguments: [playlistID.uuidString]
            ) ?? false
            guard exists else {
                throw PlaylistError.playlistNotFound(playlistID)
            }
            return try Self.insertTracksSync(
                trackIDs: trackIDs,
                intoPlaylist: playlistID,
                timestamp: now,
                in: db
            )
        }
    }

    /// Removes `trackID` from `playlistID`, compacts remaining positions to `0..<count`,
    /// and updates the playlist's cached track count, total duration, and timestamp.
    public func removeTrack(trackID: UUID, fromPlaylist playlistID: UUID) async throws {
        let now = Date()
        let playlistIDString = playlistID.uuidString
        try await dbWriter.write { db in
            let exists = try Bool.fetchOne(
                db,
                sql: "SELECT COUNT(*) > 0 FROM playlists WHERE id = ?",
                arguments: [playlistIDString]
            ) ?? false
            guard exists else {
                throw PlaylistError.playlistNotFound(playlistID)
            }
            try db.execute(
                sql: "DELETE FROM playlist_tracks WHERE playlist_id = ? AND track_id = ?",
                arguments: [playlistIDString, trackID.uuidString]
            )
            try Self.compactPlaylistPositions(playlistID: playlistIDString, in: db)
            try Self.recalculatePlaylistStats(playlistID: playlistIDString, updatedAt: now, in: db)
        }
    }

    /// Reorders tracks inside `playlistID` to match `orderedTrackIDs` and compacts positions to `0..<count`.
    /// Any existing tracks omitted from `orderedTrackIDs` are preserved at the end in their previous order.
    public func reorderTracks(inPlaylist playlistID: UUID, orderedTrackIDs: [UUID]) async throws {
        let now = Date()
        let playlistIDString = playlistID.uuidString
        try await dbWriter.write { db in
            let exists = try Bool.fetchOne(
                db,
                sql: "SELECT COUNT(*) > 0 FROM playlists WHERE id = ?",
                arguments: [playlistIDString]
            ) ?? false
            guard exists else {
                throw PlaylistError.playlistNotFound(playlistID)
            }

            let existingRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, track_id FROM playlist_tracks
                    WHERE playlist_id = ?
                    ORDER BY position ASC, added_at ASC
                    """,
                arguments: [playlistIDString]
            )
            guard !existingRows.isEmpty else { return }

            var entryIDByTrackID: [String: String] = [:]
            var existingOrder: [String] = []
            entryIDByTrackID.reserveCapacity(existingRows.count)
            existingOrder.reserveCapacity(existingRows.count)

            for row in existingRows {
                guard let entryID: String = row["id"], let trackID: String = row["track_id"] else {
                    continue
                }
                if entryIDByTrackID[trackID] == nil {
                    entryIDByTrackID[trackID] = entryID
                    existingOrder.append(trackID)
                }
            }

            var finalEntryIDs: [String] = []
            finalEntryIDs.reserveCapacity(existingOrder.count)
            var seenTrackIDs = Set<String>()

            for trackID in orderedTrackIDs {
                let key = trackID.uuidString
                if let entryID = entryIDByTrackID[key], seenTrackIDs.insert(key).inserted {
                    finalEntryIDs.append(entryID)
                }
            }
            for trackID in existingOrder where seenTrackIDs.insert(trackID).inserted {
                if let entryID = entryIDByTrackID[trackID] {
                    finalEntryIDs.append(entryID)
                }
            }

            for (position, entryID) in finalEntryIDs.enumerated() {
                try db.execute(
                    sql: "UPDATE playlist_tracks SET position = ? WHERE id = ?",
                    arguments: [position, entryID]
                )
            }
            try Self.recalculatePlaylistStats(playlistID: playlistIDString, updatedAt: now, in: db)
        }
    }

    // MARK: - Playlist Helpers

    private static func fetchPlaylistSync(id: UUID, in db: Database) -> Playlist? {
        let sql = """
            SELECT
                p.id,
                p.name,
                p.description,
                COUNT(t.id) AS track_count,
                COALESCE(SUM(t.duration), 0) AS total_duration,
                p.created_at,
                p.updated_at
            FROM playlists p
            LEFT JOIN playlist_tracks pt ON pt.playlist_id = p.id
            LEFT JOIN tracks t ON t.id = pt.track_id
            WHERE p.id = ?
            GROUP BY p.id
            LIMIT 1
            """
        return try? Playlist.fetchOne(db, sql: sql, arguments: [id.uuidString])
    }

    private static func insertTracksSync(
        trackIDs: [UUID],
        intoPlaylist playlistID: UUID,
        timestamp: Date,
        in db: Database
    ) throws -> Int {
        guard !trackIDs.isEmpty else { return 0 }
        let playlistIDString = playlistID.uuidString

        let existingRaw = try String.fetchAll(
            db,
            sql: "SELECT track_id FROM playlist_tracks WHERE playlist_id = ?",
            arguments: [playlistIDString]
        )
        var seen = Set(existingRaw.compactMap(UUID.init(uuidString:)))

        var nextPosition = (try Int.fetchOne(
            db,
            sql: "SELECT MAX(position) FROM playlist_tracks WHERE playlist_id = ?",
            arguments: [playlistIDString]
        ) ?? -1) + 1

        var insertedCount = 0
        for trackID in trackIDs {
            guard !seen.contains(trackID) else { continue }
            let trackExists = try Bool.fetchOne(
                db,
                sql: "SELECT COUNT(*) > 0 FROM tracks WHERE id = ?",
                arguments: [trackID.uuidString]
            ) ?? false
            guard trackExists else { continue }

            let entry = PlaylistTrack(
                playlistID: playlistID,
                trackID: trackID,
                position: nextPosition,
                addedAt: timestamp
            )
            try entry.insert(db)
            seen.insert(trackID)
            nextPosition += 1
            insertedCount += 1
        }

        if insertedCount > 0 {
            try recalculatePlaylistStats(playlistID: playlistIDString, updatedAt: timestamp, in: db)
        }
        return insertedCount
    }

    private static func compactPlaylistPositions(playlistID: String, in db: Database) throws {
        let entryIDs = try String.fetchAll(
            db,
            sql: """
                SELECT id FROM playlist_tracks
                WHERE playlist_id = ?
                ORDER BY position ASC, added_at ASC
                """,
            arguments: [playlistID]
        )
        for (index, entryID) in entryIDs.enumerated() {
            try db.execute(
                sql: "UPDATE playlist_tracks SET position = ? WHERE id = ?",
                arguments: [index, entryID]
            )
        }
    }

    private static func recalculatePlaylistStats(
        playlistID: String,
        updatedAt: Date,
        in db: Database
    ) throws {
        try db.execute(
            sql: """
                UPDATE playlists
                SET track_count = (
                        SELECT COUNT(t.id)
                        FROM playlist_tracks pt
                        JOIN tracks t ON t.id = pt.track_id
                        WHERE pt.playlist_id = ?
                    ),
                    total_duration = (
                        SELECT COALESCE(SUM(t.duration), 0)
                        FROM playlist_tracks pt
                        JOIN tracks t ON t.id = pt.track_id
                        WHERE pt.playlist_id = ?
                    ),
                    updated_at = ?
                WHERE id = ?
                """,
            arguments: [playlistID, playlistID, updatedAt, playlistID]
        )
    }

    // MARK: - FTS5 Search

    /// Searches `tracks_fts` across `title`, `artist`, `album_artist`, `album`, `genre`, and `file_path`.
    public func searchTracks(query: String, limit: Int = 100) async throws -> [Track] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        return try await dbWriter.read { db in
            guard let pattern = FTS5Pattern(matchingAllPrefixesIn: trimmed) else {
                return []
            }
            let sql = """
                SELECT tracks.*
                FROM tracks
                JOIN tracks_fts ON tracks_fts.rowid = tracks.rowid
                WHERE tracks_fts MATCH ?
                ORDER BY bm25(tracks_fts)
                LIMIT ?
                """
            return try Track.fetchAll(db, sql: sql, arguments: [pattern, limit])
        }
    }

    // MARK: - Schema Builders

    private static func createServerProfilesTable(in db: Database) throws {
        try db.create(table: "server_profiles") { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("protocol_type", .text).notNull()
            t.column("primary_host", .text).notNull()
            t.column("fallback_host", .text)
            t.column("port", .integer).notNull()
            t.column("use_tls", .boolean).notNull().defaults(to: true)
            t.column("pin_self_signed_tls", .boolean).notNull().defaults(to: false)
            t.column("base_path", .text).notNull().defaults(to: "/")
            t.column("username", .text)
            t.column("connection_timeout_seconds", .double).notNull().defaults(to: 15.0)
            t.column("max_concurrent_connections", .integer).notNull().defaults(to: 4)
            t.column("ignored_directory_patterns_json", .text).notNull().defaults(to: "[]")
            t.column("is_enabled", .boolean).notNull().defaults(to: true)
            t.column("created_at", .datetime).notNull()
            t.column("updated_at", .datetime).notNull()
        }
    }

    private static func createArtistsTable(in db: Database) throws {
        try db.create(table: "artists") { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("sort_name", .text)
            t.column("is_album_artist", .boolean).notNull().defaults(to: true)
            t.column("album_count", .integer).notNull().defaults(to: 0)
            t.column("track_count", .integer).notNull().defaults(to: 0)
            t.column("artwork_hash", .text)
        }
        try db.create(index: "idx_artists_name", on: "artists", columns: ["name"])
    }

    private static func createAlbumsTable(in db: Database) throws {
        try db.create(table: "albums") { t in
            t.column("id", .text).primaryKey()
            t.column("title", .text).notNull()
            t.column("album_artist", .text).notNull()
            t.column("artist_id", .text).references("artists", onDelete: .setNull)
            t.column("year", .integer)
            t.column("genre", .text)
            t.column("track_count", .integer).notNull().defaults(to: 0)
            t.column("total_duration", .double).notNull().defaults(to: 0)
            t.column("artwork_hash", .text)
            t.column("added_at", .datetime).notNull()
        }
        try db.create(index: "idx_albums_artist_id", on: "albums", columns: ["artist_id"])
        try db.create(index: "idx_albums_added_at", on: "albums", columns: ["added_at"])
    }

    private static func createTracksTable(in db: Database) throws {
        try db.create(table: "tracks") { t in
            t.column("id", .text).primaryKey()
            t.column("server_id", .text).notNull().references("server_profiles", onDelete: .cascade)
            t.column("album_id", .text).references("albums", onDelete: .setNull)
            t.column("artist_id", .text).references("artists", onDelete: .setNull)
            t.column("title", .text).notNull()
            t.column("artist", .text).notNull()
            t.column("album_artist", .text)
            t.column("album", .text)
            t.column("genre", .text)
            t.column("track_number", .integer)
            t.column("disc_number", .integer)
            t.column("year", .integer)
            t.column("duration", .double).notNull().defaults(to: 0)
            t.column("file_path", .text).notNull()

            // Incremental sync columns
            t.column("file_size", .integer).notNull().defaults(to: 0)
            t.column("remote_etag", .text)
            t.column("modified_at", .datetime)

            // Audio quality metadata
            t.column("audio_format", .text).notNull().defaults(to: "FLAC")
            t.column("bitrate", .integer)
            t.column("sample_rate", .integer)
            t.column("bit_depth", .integer)
            t.column("channels", .integer)
            t.column("replay_gain_track_db", .double)
            t.column("replay_gain_album_db", .double)

            // Artwork & lyrics
            t.column("artwork_hash", .text)
            t.column("has_embedded_lyrics", .boolean).notNull().defaults(to: false)
            t.column("sidecar_lyrics_path", .text)

            // Library & playback state
            t.column("is_favorite", .boolean).notNull().defaults(to: false)
            t.column("play_count", .integer).notNull().defaults(to: 0)
            t.column("last_played_at", .datetime)
            t.column("added_at", .datetime).notNull()

            // Offline cache
            t.column("offline_cached_path", .text)
            t.column("is_offline_available", .boolean).notNull().defaults(to: false)
        }
        try db.create(
            index: "idx_tracks_server_path",
            on: "tracks",
            columns: ["server_id", "file_path"],
            unique: true
        )
        try db.create(index: "idx_tracks_album_id", on: "tracks", columns: ["album_id"])
        try db.create(index: "idx_tracks_artist_id", on: "tracks", columns: ["artist_id"])
        try db.create(index: "idx_tracks_added_at", on: "tracks", columns: ["added_at"])
    }

    private static func createPlaylistsTable(in db: Database) throws {
        try db.create(table: "playlists") { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("description", .text)
            t.column("track_count", .integer).notNull().defaults(to: 0)
            t.column("total_duration", .double).notNull().defaults(to: 0)
            t.column("created_at", .datetime).notNull()
            t.column("updated_at", .datetime).notNull()
        }
    }

    private static func createPlaylistTracksTable(in db: Database) throws {
        try db.create(table: "playlist_tracks") { t in
            t.column("id", .text).primaryKey()
            t.column("playlist_id", .text).notNull().references("playlists", onDelete: .cascade)
            t.column("track_id", .text).notNull().references("tracks", onDelete: .cascade)
            t.column("position", .integer).notNull()
            t.column("added_at", .datetime).notNull()
        }
        try db.create(
            index: "idx_playlist_tracks_order",
            on: "playlist_tracks",
            columns: ["playlist_id", "position"]
        )
    }

    private static func createSmartPlaylistsTable(in db: Database) throws {
        try db.create(table: "smart_playlists") { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("rule_json", .text).notNull()
            t.column("created_at", .datetime).notNull()
            t.column("updated_at", .datetime).notNull()
        }
    }

    private static func createPlayHistoryTable(in db: Database) throws {
        try db.create(table: "play_history") { t in
            t.column("id", .text).primaryKey()
            t.column("track_id", .text).notNull().references("tracks", onDelete: .cascade)
            t.column("played_at", .datetime).notNull()
            t.column("duration_played", .double).notNull()
            t.column("completed", .boolean).notNull().defaults(to: false)
        }
        try db.create(
            index: "idx_play_history_track_played",
            on: "play_history",
            columns: ["track_id", "played_at"]
        )
    }

    private static func createTracksFTS5(in db: Database) throws {
        try db.execute(sql: """
            CREATE VIRTUAL TABLE tracks_fts USING fts5(
                title,
                artist,
                album_artist,
                album,
                genre,
                file_path,
                content='tracks',
                content_rowid='rowid'
            )
            """)

        try db.execute(sql: """
            CREATE TRIGGER tracks_ai AFTER INSERT ON tracks BEGIN
                INSERT INTO tracks_fts(rowid, title, artist, album_artist, album, genre, file_path)
                VALUES (new.rowid, new.title, new.artist, new.album_artist, new.album, new.genre, new.file_path);
            END
            """)

        try db.execute(sql: """
            CREATE TRIGGER tracks_ad AFTER DELETE ON tracks BEGIN
                INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album_artist, album, genre, file_path)
                VALUES ('delete', old.rowid, old.title, old.artist, old.album_artist, old.album, old.genre, old.file_path);
            END
            """)

        try db.execute(sql: """
            CREATE TRIGGER tracks_au AFTER UPDATE ON tracks BEGIN
                INSERT INTO tracks_fts(tracks_fts, rowid, title, artist, album_artist, album, genre, file_path)
                VALUES ('delete', old.rowid, old.title, old.artist, old.album_artist, old.album, old.genre, old.file_path);
                INSERT INTO tracks_fts(rowid, title, artist, album_artist, album, genre, file_path)
                VALUES (new.rowid, new.title, new.artist, new.album_artist, new.album, new.genre, new.file_path);
            END
            """)
    }
}

import Foundation
import GRDB

/// Central GRDB.swift database coordinator for the Symfonium-style iOS player.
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

        return migrator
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

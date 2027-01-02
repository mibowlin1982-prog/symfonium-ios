import Core
import Foundation
import GRDB
import Indexer

/// Lightweight album summary returned by `AppEnvironment` query helpers for Home and Library grids.
public struct AlbumSummary: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let title: String
    public let albumArtist: String
    public let artistID: UUID?
    public let year: Int?
    public let genre: String?
    public let trackCount: Int
    public let totalDuration: TimeInterval
    public let artworkHash: String?
    public let addedAt: Date
    public let playCount: Int
    public let hasFavoriteTrack: Bool
    public let lastPlayedAt: Date?

    public init(
        id: UUID,
        title: String,
        albumArtist: String,
        artistID: UUID? = nil,
        year: Int? = nil,
        genre: String? = nil,
        trackCount: Int = 0,
        totalDuration: TimeInterval = 0,
        artworkHash: String? = nil,
        addedAt: Date = Date(),
        playCount: Int = 0,
        hasFavoriteTrack: Bool = false,
        lastPlayedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.albumArtist = albumArtist
        self.artistID = artistID
        self.year = year
        self.genre = genre
        self.trackCount = trackCount
        self.totalDuration = totalDuration
        self.artworkHash = artworkHash
        self.addedAt = addedAt
        self.playCount = playCount
        self.hasFavoriteTrack = hasFavoriteTrack
        self.lastPlayedAt = lastPlayedAt
    }

    public var effectiveArtworkHash: String {
        if let artworkHash, !artworkHash.isEmpty {
            return artworkHash
        }
        return ArtworkCache.albumHash(albumTitle: title, albumArtist: albumArtist)
    }
}

/// Lightweight artist summary returned by `AppEnvironment` query helpers for Artists lists/grids.
public struct ArtistSummary: Sendable, Identifiable, Hashable {
    public let id: UUID
    public let name: String
    public let sortName: String?
    public let isAlbumArtist: Bool
    public let albumCount: Int
    public let trackCount: Int
    public let artworkHash: String?

    public init(
        id: UUID,
        name: String,
        sortName: String? = nil,
        isAlbumArtist: Bool = true,
        albumCount: Int = 0,
        trackCount: Int = 0,
        artworkHash: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sortName = sortName
        self.isAlbumArtist = isAlbumArtist
        self.albumCount = albumCount
        self.trackCount = trackCount
        self.artworkHash = artworkHash
    }
}

/// Sort orders supported by `AppEnvironment.allAlbums(sort:ascending:genre:favoriteOnly:)`.
public enum AlbumSortOption: String, Sendable, CaseIterable, Identifiable {
    case addedDate
    case title
    case artist
    case year
    case playCount

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .addedDate: return "加入日期"
        case .title: return "專輯名稱"
        case .artist: return "演出者"
        case .year: return "年份"
        case .playCount: return "播放次數"
        }
    }
}

/// Sort orders supported by `AppEnvironment.songs(sort:ascending:favoriteOnly:)`.
public enum SongSortOption: String, Sendable, CaseIterable, Identifiable {
    case title
    case artist
    case album
    case addedDate
    case playCount
    case duration

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .title: return "歌曲名稱"
        case .artist: return "演出者"
        case .album: return "專輯"
        case .addedDate: return "加入日期"
        case .playCount: return "播放次數"
        case .duration: return "長度"
        }
    }
}

/// Combined result returned by `AppEnvironment.search(query:)`.
public struct LibrarySearchResults: Sendable {
    public let albums: [AlbumSummary]
    public let artists: [ArtistSummary]
    public let tracks: [Track]

    public init(albums: [AlbumSummary] = [], artists: [ArtistSummary] = [], tracks: [Track] = []) {
        self.albums = albums
        self.artists = artists
        self.tracks = tracks
    }

    public var isEmpty: Bool {
        albums.isEmpty && artists.isEmpty && tracks.isEmpty
    }
}

// MARK: - AppEnvironment Database Query Helpers

extension AppEnvironment {
    /// Returns the most recently added albums.
    public func recentlyAddedAlbums(limit: Int = 8) async -> [AlbumSummary] {
        await fetchAlbumSummaries(
            orderClause: "a.added_at DESC",
            limit: max(1, limit)
        )
    }

    /// Returns a randomized selection of albums (e.g. for "重新探索專輯").
    public func randomAlbums(limit: Int = 12) async -> [AlbumSummary] {
        await fetchAlbumSummaries(
            orderClause: "RANDOM()",
            limit: max(1, limit)
        )
    }

    /// Returns albums ordered by the most recent track playback time.
    public func lastPlayedAlbums(limit: Int = 12) async -> [AlbumSummary] {
        await fetchAlbumSummaries(
            havingClause: "last_played_at IS NOT NULL",
            orderClause: "last_played_at DESC",
            limit: max(1, limit)
        )
    }

    /// Returns albums ordered by cumulative track play count.
    public func mostPlayedAlbums(limit: Int = 12) async -> [AlbumSummary] {
        await fetchAlbumSummaries(
            havingClause: "play_count > 0",
            orderClause: "play_count DESC, title COLLATE NOCASE ASC",
            limit: max(1, limit)
        )
    }

    /// Returns all albums filtered and sorted for the Albums library tab.
    public func allAlbums(
        sort: AlbumSortOption = .addedDate,
        ascending: Bool = false,
        genre: String? = nil,
        favoriteOnly: Bool = false,
        searchQuery: String? = nil
    ) async -> [AlbumSummary] {
        var conditions: [String] = []
        var arguments: [DatabaseValueConvertible] = []

        if let genre, !genre.isEmpty {
            conditions.append("LOWER(a.genre) = LOWER(?)")
            arguments.append(genre)
        }
        if let searchQuery, !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let pattern = "%\(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines))%"
            conditions.append("(a.title LIKE ? OR a.album_artist LIKE ?)")
            arguments.append(pattern)
            arguments.append(pattern)
        }

        let havingClause = favoriteOnly ? "has_favorite > 0" : nil
        let direction = ascending ? "ASC" : "DESC"
        let orderClause: String
        switch sort {
        case .addedDate: orderClause = "a.added_at \(direction)"
        case .title: orderClause = "a.title COLLATE NOCASE \(direction)"
        case .artist: orderClause = "a.album_artist COLLATE NOCASE \(direction), a.title COLLATE NOCASE ASC"
        case .year: orderClause = "COALESCE(a.year, 0) \(direction), a.title COLLATE NOCASE ASC"
        case .playCount: orderClause = "play_count \(direction), a.title COLLATE NOCASE ASC"
        }

        let whereSQL = conditions.isEmpty ? nil : conditions.joined(separator: " AND ")
        return await fetchAlbumSummaries(
            whereClause: whereSQL,
            havingClause: havingClause,
            orderClause: orderClause,
            limit: nil,
            arguments: arguments
        )
    }

    /// Returns all artists ordered by name.
    public func artists(searchQuery: String? = nil, albumArtistsOnly: Bool = false) async -> [ArtistSummary] {
        let trimmed = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            return try await database.dbWriter.read { db in
                var clauses: [String] = []
                var args: [DatabaseValueConvertible] = []
                if albumArtistsOnly {
                    clauses.append("is_album_artist = 1")
                }
                if !trimmed.isEmpty {
                    clauses.append("name LIKE ?")
                    args.append("%\(trimmed)%")
                }
                let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
                let sql = """
                    SELECT id, name, sort_name, is_album_artist, album_count, track_count, artwork_hash
                    FROM artists
                    \(whereSQL)
                    ORDER BY COALESCE(sort_name, name) COLLATE NOCASE ASC
                    """
                let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
                return rows.compactMap { row in
                    guard let idStr: String = row["id"], let uuid = UUID(uuidString: idStr) else {
                        return nil
                    }
                    return ArtistSummary(
                        id: uuid,
                        name: row["name"] ?? "未知演出者",
                        sortName: row["sort_name"],
                        isAlbumArtist: row["is_album_artist"] ?? true,
                        albumCount: row["album_count"] ?? 0,
                        trackCount: row["track_count"] ?? 0,
                        artworkHash: row["artwork_hash"]
                    )
                }
            }
        } catch {
            return []
        }
    }

    /// Returns favorite tracks ordered by most recently played then title.
    public func favoriteTracks(limit: Int = 50) async -> [Track] {
        do {
            return try await database.dbWriter.read { db in
                try Track
                    .filter(Column("is_favorite") == true)
                    .order(Column("last_played_at").desc, Column("title").collating(.localizedCaseInsensitiveCompare))
                    .limit(max(1, limit))
                    .fetchAll(db)
            }
        } catch {
            return []
        }
    }

    /// Returns tracks belonging to `albumID`, sorted by disc and track number.
    public func tracks(inAlbum albumID: UUID) async -> [Track] {
        do {
            return try await database.dbWriter.read { db in
                try Track
                    .filter(Column("album_id") == albumID.uuidString)
                    .order(
                        Column("disc_number").asc,
                        Column("track_number").asc,
                        Column("title").collating(.localizedCaseInsensitiveCompare)
                    )
                    .fetchAll(db)
            }
        } catch {
            return []
        }
    }

    /// Returns albums for `artistID`, including compilation albums containing any track by that artist.
    public func albums(forArtist artistID: UUID) async -> [AlbumSummary] {
        let idStr = artistID.uuidString
        return await fetchAlbumSummaries(
            whereClause: "a.artist_id = ? OR a.id IN (SELECT DISTINCT album_id FROM tracks WHERE artist_id = ? AND album_id IS NOT NULL)",
            orderClause: "COALESCE(a.year, 0) DESC, a.title COLLATE NOCASE ASC",
            limit: nil,
            arguments: [idStr, idStr]
        )
    }

    /// Resolves the `AlbumSummary` corresponding to `track` (by `albumID` first, then by album title).
    public func albumSummary(for track: Track) async -> AlbumSummary? {
        if let albumID = track.albumID {
            let matches = await fetchAlbumSummaries(
                whereClause: "a.id = ?",
                orderClause: "a.title COLLATE NOCASE ASC",
                limit: 1,
                arguments: [albumID.uuidString]
            )
            if let first = matches.first {
                return first
            }
        }
        let trimmedTitle = track.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedTitle.isEmpty else { return nil }
        let matches = await fetchAlbumSummaries(
            whereClause: "LOWER(a.title) = LOWER(?)",
            orderClause: "a.track_count DESC",
            limit: 1,
            arguments: [trimmedTitle]
        )
        return matches.first
    }

    /// Resolves the `ArtistSummary` corresponding to `track` (by `artistID` first, then by artist name).
    public func artistSummary(for track: Track) async -> ArtistSummary? {
        do {
            return try await database.dbWriter.read { db in
                if let artistID = track.artistID,
                   let row = try Row.fetchOne(
                       db,
                       sql: """
                           SELECT id, name, sort_name, is_album_artist, album_count, track_count, artwork_hash
                           FROM artists WHERE id = ? LIMIT 1
                           """,
                       arguments: [artistID.uuidString]
                   ),
                   let idStr: String = row["id"], let uuid = UUID(uuidString: idStr) {
                    return ArtistSummary(
                        id: uuid,
                        name: row["name"] ?? track.artistName,
                        sortName: row["sort_name"],
                        isAlbumArtist: row["is_album_artist"] ?? true,
                        albumCount: row["album_count"] ?? 0,
                        trackCount: row["track_count"] ?? 0,
                        artworkHash: row["artwork_hash"]
                    )
                }

                let trimmedName = track.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedName.isEmpty,
                      let row = try Row.fetchOne(
                          db,
                          sql: """
                              SELECT id, name, sort_name, is_album_artist, album_count, track_count, artwork_hash
                              FROM artists WHERE LOWER(name) = LOWER(?) LIMIT 1
                              """,
                          arguments: [trimmedName]
                      ),
                      let idStr: String = row["id"], let uuid = UUID(uuidString: idStr) else {
                    return nil
                }
                return ArtistSummary(
                    id: uuid,
                    name: row["name"] ?? trimmedName,
                    sortName: row["sort_name"],
                    isAlbumArtist: row["is_album_artist"] ?? true,
                    albumCount: row["album_count"] ?? 0,
                    trackCount: row["track_count"] ?? 0,
                    artworkHash: row["artwork_hash"]
                )
            }
        } catch {
            return nil
        }
    }

    /// Returns tracks for `artistID`.
    public func tracks(forArtist artistID: UUID) async -> [Track] {
        do {
            return try await database.dbWriter.read { db in
                try Track
                    .filter(Column("artist_id") == artistID.uuidString)
                    .order(
                        Column("album").collating(.localizedCaseInsensitiveCompare),
                        Column("disc_number").asc,
                        Column("track_number").asc,
                        Column("title").collating(.localizedCaseInsensitiveCompare)
                    )
                    .fetchAll(db)
            }
        } catch {
            return []
        }
    }

    /// Returns all tracks sorted and filtered for the Songs tab.
    public func songs(
        sort: SongSortOption = .title,
        ascending: Bool = true,
        favoriteOnly: Bool = false,
        genre: String? = nil,
        searchQuery: String? = nil,
        limit: Int? = nil
    ) async -> [Track] {
        let trimmed = searchQuery?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            return try await database.dbWriter.read { db in
                var clauses: [String] = []
                var args: [DatabaseValueConvertible] = []

                if favoriteOnly {
                    clauses.append("is_favorite = 1")
                }
                if let genre, !genre.isEmpty {
                    clauses.append("LOWER(genre) = LOWER(?)")
                    args.append(genre)
                }
                if !trimmed.isEmpty {
                    clauses.append("(title LIKE ? OR artist LIKE ? OR album LIKE ?)")
                    let pattern = "%\(trimmed)%"
                    args.append(pattern)
                    args.append(pattern)
                    args.append(pattern)
                }

                let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
                let direction = ascending ? "ASC" : "DESC"
                let orderSQL: String
                switch sort {
                case .title: orderSQL = "title COLLATE NOCASE \(direction)"
                case .artist: orderSQL = "artist COLLATE NOCASE \(direction), title COLLATE NOCASE ASC"
                case .album: orderSQL = "album COLLATE NOCASE \(direction), disc_number ASC, track_number ASC"
                case .addedDate: orderSQL = "added_at \(direction)"
                case .playCount: orderSQL = "play_count \(direction), title COLLATE NOCASE ASC"
                case .duration: orderSQL = "duration \(direction)"
                }

                let limitSQL = limit.map { "LIMIT \(max(1, $0))" } ?? ""
                let sql = "SELECT * FROM tracks \(whereSQL) ORDER BY \(orderSQL) \(limitSQL)"
                return try Track.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            }
        } catch {
            return []
        }
    }

    /// Returns a list of distinct non-empty genres present in the library.
    public func allGenres() async -> [String] {
        do {
            return try await database.dbWriter.read { db in
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT genre FROM tracks
                        WHERE genre IS NOT NULL AND TRIM(genre) != ''
                        ORDER BY genre COLLATE NOCASE ASC
                        """
                )
            }
        } catch {
            return []
        }
    }

    /// Returns basic library counts for dashboard/settings summaries.
    public func libraryCounts() async -> (albums: Int, artists: Int, tracks: Int) {
        do {
            return try await database.dbWriter.read { db in
                let albums = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM albums") ?? 0
                let artists = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM artists") ?? 0
                let tracks = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracks") ?? 0
                return (albums, artists, tracks)
            }
        } catch {
            return (0, 0, 0)
        }
    }

    /// Returns random tracks for quick mix playback.
    public func randomTracks(limit: Int = 50) async -> [Track] {
        do {
            return try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: "SELECT * FROM tracks ORDER BY RANDOM() LIMIT ?",
                    arguments: [max(1, limit)]
                )
            }
        } catch {
            return []
        }
    }

    /// Returns shuffled smart-shuffle recommendations matching the seed track's genre(s) or artist/album artist.
    /// Interleaves genre matches (other artists) with same-artist tracks, and pads with random library tracks
    /// if fewer than 15 related tracks exist so the smart queue always stays varied.
    public func smartShuffleTracks(
        seedTrack: Track,
        excluding excludedIDs: Set<UUID> = [],
        limit: Int = 40
    ) async -> [Track] {
        let targetCount = max(1, limit)
        let excludedSet = excludedIDs.union([seedTrack.id])
        let ignoredArtists: Set<String> = ["", "unknown artist", "unknown", "various artists", "未知演出者", "群星"]
        let ignoredGenres: Set<String> = ["", "unknown", "未知曲風", "other", "其他"]

        let rawArtist = seedTrack.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedArtist = ignoredArtists.contains(rawArtist.lowercased()) ? nil : rawArtist
        let rawAlbumArtist = seedTrack.albumArtistName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedAlbumArtist = ignoredArtists.contains(rawAlbumArtist.lowercased()) ? nil : rawAlbumArtist

        let genreTokens: [String] = (seedTrack.genre ?? "")
            .components(separatedBy: CharacterSet(charactersIn: "/,;|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !ignoredGenres.contains($0) && $0.count >= 2 }

        do {
            let candidates = try await database.dbWriter.read { db -> (sameArtist: [Track], sameGenre: [Track], fallback: [Track]) in
                var sameArtist: [Track] = []
                var sameGenre: [Track] = []

                // 1. Same artist / album artist / artist_id.
                var artistClauses: [String] = []
                var artistArgs: [DatabaseValueConvertible] = []
                if let artistID = seedTrack.artistID {
                    artistClauses.append("artist_id = ?")
                    artistArgs.append(artistID.uuidString)
                }
                if let normalizedArtist {
                    artistClauses.append("LOWER(artist) = LOWER(?)")
                    artistArgs.append(normalizedArtist)
                    artistClauses.append("LOWER(album_artist) = LOWER(?)")
                    artistArgs.append(normalizedArtist)
                }
                if let normalizedAlbumArtist, normalizedAlbumArtist.lowercased() != normalizedArtist?.lowercased() {
                    artistClauses.append("LOWER(artist) = LOWER(?)")
                    artistArgs.append(normalizedAlbumArtist)
                    artistClauses.append("LOWER(album_artist) = LOWER(?)")
                    artistArgs.append(normalizedAlbumArtist)
                }
                if !artistClauses.isEmpty {
                    let sql = "SELECT * FROM tracks WHERE (\(artistClauses.joined(separator: " OR "))) ORDER BY RANDOM() LIMIT ?"
                    artistArgs.append(targetCount)
                    sameArtist = try Track.fetchAll(db, sql: sql, arguments: StatementArguments(artistArgs))
                }

                // 2. Similar genre tokens.
                if !genreTokens.isEmpty {
                    var genreClauses: [String] = []
                    var genreArgs: [DatabaseValueConvertible] = []
                    for token in genreTokens.prefix(4) {
                        genreClauses.append("LOWER(genre) LIKE ?")
                        genreArgs.append("%\(token)%")
                    }
                    let sql = "SELECT * FROM tracks WHERE genre IS NOT NULL AND (\(genreClauses.joined(separator: " OR "))) ORDER BY RANDOM() LIMIT ?"
                    genreArgs.append(targetCount * 2)
                    sameGenre = try Track.fetchAll(db, sql: sql, arguments: StatementArguments(genreArgs))
                }

                // 3. Random fallback pool if matches are scarce.
                let fallback = try Track.fetchAll(
                    db,
                    sql: "SELECT * FROM tracks ORDER BY RANDOM() LIMIT ?",
                    arguments: [targetCount * 2]
                )
                return (sameArtist, sameGenre, fallback)
            }

            var seen = excludedSet
            let uniqueArtist = candidates.sameArtist.filter { seen.insert($0.id).inserted }
            let uniqueGenre = candidates.sameGenre.filter { seen.insert($0.id).inserted }

            // Interleave ~2 genre matches (different artists) per 1 same-artist match for radio-like variety.
            var mixed: [Track] = []
            mixed.reserveCapacity(targetCount)
            var gi = 0
            var ai = 0
            while mixed.count < targetCount && (gi < uniqueGenre.count || ai < uniqueArtist.count) {
                for _ in 0..<2 where gi < uniqueGenre.count && mixed.count < targetCount {
                    mixed.append(uniqueGenre[gi])
                    gi += 1
                }
                if ai < uniqueArtist.count && mixed.count < targetCount {
                    mixed.append(uniqueArtist[ai])
                    ai += 1
                }
            }

            let minDesiredCount = min(targetCount, 15)
            if mixed.count < minDesiredCount {
                for track in candidates.fallback where mixed.count < targetCount {
                    if seen.insert(track.id).inserted {
                        mixed.append(track)
                    }
                }
            }

            return Array(mixed.prefix(targetCount))
        } catch {
            return []
        }
    }

    /// Full-text search across tracks (FTS5) plus matching albums and artists.
    public func search(query: String, limit: Int = 50) async -> LibrarySearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return LibrarySearchResults() }

        let tracks = (try? await database.searchTracks(query: trimmed, limit: limit)) ?? []
        let albums = await allAlbums(sort: .title, ascending: true, searchQuery: trimmed)
        let matchingArtists = await artists(searchQuery: trimmed)
        return LibrarySearchResults(
            albums: Array(albums.prefix(limit)),
            artists: Array(matchingArtists.prefix(limit)),
            tracks: tracks
        )
    }

    // MARK: - Private SQL Builder

    private func fetchAlbumSummaries(
        whereClause: String? = nil,
        havingClause: String? = nil,
        orderClause: String,
        limit: Int?,
        arguments: [DatabaseValueConvertible] = []
    ) async -> [AlbumSummary] {
        let statementArgs = StatementArguments(arguments) ?? StatementArguments()
        do {
            return try await database.dbWriter.read { db in
                let whereSQL = whereClause.map { "WHERE \($0)" } ?? ""
                let innerSQL = """
                    SELECT
                        a.id,
                        a.title,
                        a.album_artist,
                        a.artist_id,
                        a.year,
                        a.genre,
                        a.track_count,
                        a.total_duration,
                        COALESCE(a.artwork_hash, MAX(t.artwork_hash)) AS artwork_hash,
                        a.added_at,
                        COALESCE(SUM(t.play_count), 0) AS play_count,
                        COALESCE(MAX(CASE WHEN t.is_favorite = 1 THEN 1 ELSE 0 END), 0) AS has_favorite,
                        MAX(t.last_played_at) AS last_played_at
                    FROM albums a
                    LEFT JOIN tracks t ON t.album_id = a.id
                    \(whereSQL)
                    GROUP BY a.id
                    """
                let outerWhere: String
                if let havingClause, !havingClause.isEmpty {
                    outerWhere = "WHERE \(havingClause)"
                } else {
                    outerWhere = ""
                }
                let limitSQL = limit.map { "LIMIT \($0)" } ?? ""
                let sql = """
                    SELECT * FROM (\(innerSQL)) AS a
                    \(outerWhere)
                    ORDER BY \(orderClause)
                    \(limitSQL)
                    """
                let rows = try Row.fetchAll(db, sql: sql, arguments: statementArgs)
                return rows.compactMap { row in
                    guard let idStr: String = row["id"], let id = UUID(uuidString: idStr) else {
                        return nil
                    }
                    let artistID: UUID? = (row["artist_id"] as String?).flatMap(UUID.init(uuidString:))
                    let hasFavInt: Int = row["has_favorite"] ?? 0
                    return AlbumSummary(
                        id: id,
                        title: row["title"] ?? "未知專輯",
                        albumArtist: row["album_artist"] ?? "未知演出者",
                        artistID: artistID,
                        year: row["year"],
                        genre: row["genre"],
                        trackCount: row["track_count"] ?? 0,
                        totalDuration: row["total_duration"] ?? 0,
                        artworkHash: row["artwork_hash"],
                        addedAt: row["added_at"] ?? Date(),
                        playCount: row["play_count"] ?? 0,
                        hasFavoriteTrack: hasFavInt > 0,
                        lastPlayedAt: row["last_played_at"]
                    )
                }
            }
        } catch {
            return []
        }
    }
}

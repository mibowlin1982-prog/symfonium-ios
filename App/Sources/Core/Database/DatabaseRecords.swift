import Foundation
import GRDB

private enum DatabaseRecordError: Error {
    case invalidUUID(String)
}

private func decodeUUID(_ string: String) throws -> UUID {
    guard let uuid = UUID(uuidString: string) else {
        throw DatabaseRecordError.invalidUUID(string)
    }
    return uuid
}

private func decodeOptionalUUID(_ string: String?) throws -> UUID? {
    guard let string else { return nil }
    return try decodeUUID(string)
}

// MARK: - ServerProfile

extension ServerProfile: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "server_profiles"

    public init(row: Row) throws {
        let id = try decodeUUID(row["id"])
        let protocolRaw: String = row["protocol_type"]
        let protocolType = ServerProtocol(rawValue: protocolRaw) ?? .webdav
        let patternsJSON: String = row["ignored_directory_patterns_json"]
        let patternsData = Data(patternsJSON.utf8)
        let patterns = (try? JSONDecoder().decode([String].self, from: patternsData))
            ?? ServerProfile.defaultSynologyIgnoredPatterns
        let basePath: String = row["base_path"]
        let foldersJSON: String? = row["library_folders_json"]
        let decodedFolders: [LibraryFolder]
        if let foldersJSON,
           let foldersData = foldersJSON.data(using: .utf8),
           let parsed = try? JSONDecoder().decode([LibraryFolder].self, from: foldersData),
           !parsed.isEmpty {
            decodedFolders = parsed
        } else {
            decodedFolders = [LibraryFolder(path: basePath, kind: .music)]
        }
        let allowSelfSigned: Bool = row["allow_self_signed_for_host"] ?? false

        self.init(
            id: id,
            name: row["name"],
            protocolType: protocolType,
            primaryHost: row["primary_host"],
            fallbackHost: row["fallback_host"],
            port: row["port"],
            useTLS: row["use_tls"],
            pinSelfSignedTLS: row["pin_self_signed_tls"],
            allowSelfSignedForHost: allowSelfSigned,
            basePath: basePath,
            libraryFolders: decodedFolders,
            username: row["username"],
            connectionTimeoutSeconds: row["connection_timeout_seconds"],
            maxConcurrentConnections: row["max_concurrent_connections"],
            ignoredDirectoryPatterns: patterns,
            isEnabled: row["is_enabled"],
            createdAt: row["created_at"],
            updatedAt: row["updated_at"]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        let patternsData = try JSONEncoder().encode(ignoredDirectoryPatterns)
        let patternsJSON = String(data: patternsData, encoding: .utf8) ?? "[]"
        let foldersData = try JSONEncoder().encode(effectiveLibraryFolders)
        let foldersJSON = String(data: foldersData, encoding: .utf8) ?? "[]"

        container["id"] = id.uuidString
        container["name"] = name
        container["protocol_type"] = protocolType.rawValue
        container["primary_host"] = primaryHost
        container["fallback_host"] = fallbackHost
        container["port"] = port
        container["use_tls"] = useTLS
        container["pin_self_signed_tls"] = pinSelfSignedTLS
        container["allow_self_signed_for_host"] = allowSelfSignedForHost
        container["base_path"] = basePath
        container["library_folders_json"] = foldersJSON
        container["username"] = username
        container["connection_timeout_seconds"] = connectionTimeoutSeconds
        container["max_concurrent_connections"] = maxConcurrentConnections
        container["ignored_directory_patterns_json"] = patternsJSON
        container["is_enabled"] = isEnabled
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
    }
}

// MARK: - Artist

extension Artist: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "artists"

    public init(row: Row) throws {
        self.init(
            id: try decodeUUID(row["id"]),
            name: row["name"],
            sortName: row["sort_name"],
            isAlbumArtist: row["is_album_artist"],
            albumCount: row["album_count"],
            trackCount: row["track_count"],
            artworkHash: row["artwork_hash"]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.uuidString
        container["name"] = name
        container["sort_name"] = sortName
        container["is_album_artist"] = isAlbumArtist
        container["album_count"] = albumCount
        container["track_count"] = trackCount
        container["artwork_hash"] = artworkHash
    }
}

// MARK: - Album

extension Album: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "albums"

    public init(row: Row) throws {
        self.init(
            id: try decodeUUID(row["id"]),
            title: row["title"],
            albumArtist: row["album_artist"],
            artistID: try decodeOptionalUUID(row["artist_id"]),
            year: row["year"],
            genre: row["genre"],
            trackCount: row["track_count"],
            totalDuration: row["total_duration"],
            artworkHash: row["artwork_hash"],
            addedAt: row["added_at"]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.uuidString
        container["title"] = title
        container["album_artist"] = albumArtist
        container["artist_id"] = artistID?.uuidString
        container["year"] = year
        container["genre"] = genre
        container["track_count"] = trackCount
        container["total_duration"] = totalDuration
        container["artwork_hash"] = artworkHash
        container["added_at"] = addedAt
    }
}

// MARK: - Track

extension Track: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "tracks"

    public init(row: Row) throws {
        self.init(
            id: try decodeUUID(row["id"]),
            serverID: try decodeUUID(row["server_id"]),
            albumID: try decodeOptionalUUID(row["album_id"]),
            artistID: try decodeOptionalUUID(row["artist_id"]),
            title: row["title"],
            artistName: row["artist"],
            albumArtistName: row["album_artist"],
            albumTitle: row["album"],
            genre: row["genre"],
            trackNumber: row["track_number"],
            discNumber: row["disc_number"],
            year: row["year"],
            duration: row["duration"],
            filePath: row["file_path"],
            fileSize: row["file_size"],
            remoteETag: row["remote_etag"],
            modifiedAt: row["modified_at"],
            audioFormat: row["audio_format"],
            bitrate: row["bitrate"],
            sampleRate: row["sample_rate"],
            bitDepth: row["bit_depth"],
            channels: row["channels"],
            replayGainTrackDB: row["replay_gain_track_db"],
            replayGainAlbumDB: row["replay_gain_album_db"],
            artworkHash: row["artwork_hash"],
            hasEmbeddedLyrics: row["has_embedded_lyrics"],
            sidecarLyricsPath: row["sidecar_lyrics_path"],
            isFavorite: row["is_favorite"],
            playCount: row["play_count"],
            lastPlayedAt: row["last_played_at"],
            addedAt: row["added_at"],
            cueSheetPath: row["cue_sheet_path"],
            cueTrackNumber: row["cue_track_number"],
            cueStartTime: row["cue_start_time"],
            cueEndTime: row["cue_end_time"],
            offlineCachedPath: row["offline_cached_path"],
            isOfflineAvailable: row["is_offline_available"]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.uuidString
        container["server_id"] = serverID.uuidString
        container["album_id"] = albumID?.uuidString
        container["artist_id"] = artistID?.uuidString
        container["title"] = title
        container["artist"] = artistName
        container["album_artist"] = albumArtistName
        container["album"] = albumTitle
        container["genre"] = genre
        container["track_number"] = trackNumber
        container["disc_number"] = discNumber
        container["year"] = year
        container["duration"] = duration
        container["file_path"] = filePath
        container["file_size"] = fileSize
        container["remote_etag"] = remoteETag
        container["modified_at"] = modifiedAt
        container["audio_format"] = audioFormat
        container["bitrate"] = bitrate
        container["sample_rate"] = sampleRate
        container["bit_depth"] = bitDepth
        container["channels"] = channels
        container["replay_gain_track_db"] = replayGainTrackDB
        container["replay_gain_album_db"] = replayGainAlbumDB
        container["artwork_hash"] = artworkHash
        container["has_embedded_lyrics"] = hasEmbeddedLyrics
        container["sidecar_lyrics_path"] = sidecarLyricsPath
        container["is_favorite"] = isFavorite
        container["play_count"] = playCount
        container["last_played_at"] = lastPlayedAt
        container["added_at"] = addedAt
        container["cue_sheet_path"] = cueSheetPath
        container["cue_track_number"] = cueTrackNumber
        container["cue_start_time"] = cueStartTime
        container["cue_end_time"] = cueEndTime
        container["offline_cached_path"] = offlineCachedPath
        container["is_offline_available"] = isOfflineAvailable
    }
}

// MARK: - Playlist

extension Playlist: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "playlists"

    public init(row: Row) throws {
        self.init(
            id: try decodeUUID(row["id"]),
            name: row["name"],
            description: row["description"],
            trackCount: row["track_count"],
            totalDuration: row["total_duration"],
            createdAt: row["created_at"],
            updatedAt: row["updated_at"]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.uuidString
        container["name"] = name
        container["description"] = description
        container["track_count"] = trackCount
        container["total_duration"] = totalDuration
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
    }
}

// MARK: - PlaylistTrack

extension PlaylistTrack: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "playlist_tracks"

    public init(row: Row) throws {
        self.init(
            id: try decodeUUID(row["id"]),
            playlistID: try decodeUUID(row["playlist_id"]),
            trackID: try decodeUUID(row["track_id"]),
            position: row["position"],
            addedAt: row["added_at"]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.uuidString
        container["playlist_id"] = playlistID.uuidString
        container["track_id"] = trackID.uuidString
        container["position"] = position
        container["added_at"] = addedAt
    }
}

// MARK: - SmartPlaylistRule

extension SmartPlaylistRule: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "smart_playlists"

    public init(row: Row) throws {
        let ruleJSON: String = row["rule_json"]
        let data = Data(ruleJSON.utf8)
        self = try JSONDecoder().decode(SmartPlaylistRule.self, from: data)
    }

    public func encode(to container: inout PersistenceContainer) throws {
        let data = try JSONEncoder().encode(self)
        let ruleJSON = String(data: data, encoding: .utf8) ?? "{}"

        container["id"] = id.uuidString
        container["name"] = name
        container["rule_json"] = ruleJSON
        container["created_at"] = createdAt
        container["updated_at"] = updatedAt
    }
}

// MARK: - PlayHistoryEntry

extension PlayHistoryEntry: TableRecord, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "play_history"

    public init(row: Row) throws {
        self.init(
            id: try decodeUUID(row["id"]),
            trackID: try decodeUUID(row["track_id"]),
            playedAt: row["played_at"],
            durationPlayed: row["duration_played"],
            completed: row["completed"]
        )
    }

    public func encode(to container: inout PersistenceContainer) throws {
        container["id"] = id.uuidString
        container["track_id"] = trackID.uuidString
        container["played_at"] = playedAt
        container["duration_played"] = durationPlayed
        container["completed"] = completed
    }
}

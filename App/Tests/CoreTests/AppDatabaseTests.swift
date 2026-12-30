import GRDB
import XCTest
@testable import Core

final class AppDatabaseTests: XCTestCase {
    func testMigrationsCreateAllTablesAndFTS5() throws {
        let appDB = try AppDatabase.makeInMemory()

        try appDB.dbWriter.read { db in
            let expectedTables = [
                "server_profiles",
                "artists",
                "albums",
                "tracks",
                "playlists",
                "playlist_tracks",
                "smart_playlists",
                "play_history",
                "tracks_fts"
            ]

            for table in expectedTables {
                let exists = try Bool.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) > 0 FROM sqlite_master WHERE name = ?",
                    arguments: [table]
                )
                XCTAssertEqual(exists, true, "Missing expected table: \(table)")
            }

            let trackColumns = try db.columns(in: "tracks").map(\.name)
            XCTAssertTrue(trackColumns.contains("remote_etag"))
            XCTAssertTrue(trackColumns.contains("modified_at"))
            XCTAssertTrue(trackColumns.contains("file_size"))
        }
    }

    func testCRUDAndFTS5SearchAcrossTracks() async throws {
        let appDB = try AppDatabase.makeInMemory()
        let server = ServerProfile.synologyDS223Preset(
            primaryLANHost: "192.168.1.50",
            fallbackDDNSHost: "nas.synology.me",
            username: "music"
        )
        let artist = Artist(name: "Miles Davis", sortName: "Davis, Miles", albumCount: 1, trackCount: 1)
        let album = Album(title: "Kind of Blue", albumArtist: "Miles Davis", artistID: artist.id, year: 1959, genre: "Jazz")
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let track = Track(
            serverID: server.id,
            albumID: album.id,
            artistID: artist.id,
            title: "So What",
            artistName: "Miles Davis",
            albumArtistName: "Miles Davis",
            albumTitle: "Kind of Blue",
            genre: "Jazz",
            trackNumber: 1,
            duration: 562,
            filePath: "/Jazz/Miles Davis/Kind of Blue/01 So What.flac",
            fileSize: 120_450_000,
            remoteETag: "\"etag-12345\"",
            modifiedAt: modified,
            audioFormat: "FLAC",
            bitrate: 2750,
            sampleRate: 96000,
            bitDepth: 24
        )
        let playlist = Playlist(name: "Late Night", trackCount: 1, totalDuration: 562)
        let playlistTrack = PlaylistTrack(playlistID: playlist.id, trackID: track.id, position: 0)
        let smartRule = SmartPlaylistRule(name: "Lossless Jazz", conditions: [
            .init(field: .genre, op: .equals, value: .string("Jazz"))
        ])
        let history = PlayHistoryEntry(trackID: track.id, durationPlayed: 562, completed: true)

        try await appDB.dbWriter.write { db in
            try server.insert(db)
            try artist.insert(db)
            try album.insert(db)
            try track.insert(db)
            try playlist.insert(db)
            try playlistTrack.insert(db)
            try smartRule.insert(db)
            try history.insert(db)
        }

        let fetchedTrack = try await appDB.dbWriter.read { db in
            try Track.fetchOne(db, key: track.id.uuidString)
        }
        XCTAssertEqual(fetchedTrack?.remoteETag, "\"etag-12345\"")
        XCTAssertEqual(fetchedTrack?.fileSize, 120_450_000)

        let ftsMatches = try await appDB.searchTracks(query: "Kind of Blue")
        XCTAssertEqual(ftsMatches.count, 1)
        XCTAssertEqual(ftsMatches.first?.id, track.id)
    }
}

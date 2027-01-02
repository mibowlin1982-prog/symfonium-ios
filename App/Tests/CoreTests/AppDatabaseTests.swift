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

    func testPlaylistCRUDOrderingDedupeAndCascadeDelete() async throws {
        let appDB = try AppDatabase.makeInMemory()
        let server = ServerProfile.synologyDS223Preset(
            primaryLANHost: "192.168.1.50",
            fallbackDDNSHost: "nas.synology.me",
            username: "music"
        )
        let trackA = Track(
            serverID: server.id,
            title: "So What",
            artistName: "Miles Davis",
            albumTitle: "Kind of Blue",
            duration: 562,
            filePath: "/Jazz/01 So What.flac",
            audioFormat: "FLAC",
            bitrate: 2750
        )
        let trackB = Track(
            serverID: server.id,
            title: "Freddie Freeloader",
            artistName: "Miles Davis",
            albumTitle: "Kind of Blue",
            duration: 586,
            filePath: "/Jazz/02 Freddie Freeloader.flac",
            audioFormat: "FLAC",
            bitrate: 2680
        )
        let trackC = Track(
            serverID: server.id,
            title: "Blue in Green",
            artistName: "Miles Davis",
            albumTitle: "Kind of Blue",
            duration: 337,
            filePath: "/Jazz/03 Blue in Green.flac",
            audioFormat: "FLAC",
            bitrate: 2510
        )

        try await appDB.dbWriter.write { db in
            try server.insert(db)
            try trackA.insert(db)
            try trackB.insert(db)
            try trackC.insert(db)
        }

        // Empty name must fail.
        do {
            _ = try await appDB.createPlaylist(name: "   ")
            XCTFail("Expected PlaylistError.emptyName")
        } catch let error as PlaylistError {
            XCTAssertEqual(error, .emptyName)
        }

        // Create playlist with initial tracks (including a duplicate in input).
        let created = try await appDB.createPlaylist(
            name: "  深夜爵士  ",
            description: "  Relaxing vinyl rips  ",
            trackIDs: [trackA.id, trackB.id, trackA.id]
        )
        XCTAssertEqual(created.name, "深夜爵士")
        XCTAssertEqual(created.description, "Relaxing vinyl rips")
        XCTAssertEqual(created.trackCount, 2)
        XCTAssertEqual(created.totalDuration, 562 + 586, accuracy: 0.01)

        // Adding duplicate returns false; adding new track returns true.
        let addedDup = try await appDB.addTrack(trackID: trackA.id, toPlaylist: created.id)
        XCTAssertFalse(addedDup)
        let addedNew = try await appDB.addTrack(trackID: trackC.id, toPlaylist: created.id)
        XCTAssertTrue(addedNew)

        let tracksInOrder = try await appDB.fetchTracks(inPlaylist: created.id)
        XCTAssertEqual(tracksInOrder.map(\.id), [trackA.id, trackB.id, trackC.id])

        // Membership lookup.
        let memberships = try await appDB.playlistIDs(containingTrack: trackB.id)
        XCTAssertEqual(memberships, Set([created.id]))

        // Rename preserves description.
        try await appDB.renamePlaylist(id: created.id, name: "夜間爵士精選")
        let renamed = try await appDB.fetchPlaylist(id: created.id)
        XCTAssertEqual(renamed?.name, "夜間爵士精選")
        XCTAssertEqual(renamed?.description, "Relaxing vinyl rips")
        XCTAssertEqual(renamed?.trackCount, 3)

        // Removing middle track preserves order and compacts positions to 0, 1.
        try await appDB.removeTrack(trackID: trackB.id, fromPlaylist: created.id)
        let afterRemove = try await appDB.fetchTracks(inPlaylist: created.id)
        XCTAssertEqual(afterRemove.map(\.id), [trackA.id, trackC.id])

        let positions = try await appDB.dbWriter.read { db in
            try Int.fetchAll(
                db,
                sql: "SELECT position FROM playlist_tracks WHERE playlist_id = ? ORDER BY position ASC",
                arguments: [created.id.uuidString]
            )
        }
        XCTAssertEqual(positions, [0, 1])

        let refreshed = try await appDB.fetchPlaylist(id: created.id)
        XCTAssertEqual(refreshed?.trackCount, 2)
        XCTAssertEqual(refreshed?.totalDuration ?? 0, 562 + 337, accuracy: 0.01)

        // Batch add skips duplicates and nonexistent track IDs.
        let batchAdded = try await appDB.addTracks(
            trackIDs: [trackA.id, trackB.id, UUID()],
            toPlaylist: created.id
        )
        XCTAssertEqual(batchAdded, 1)

        // Delete playlist cascades playlist_tracks but preserves tracks table.
        try await appDB.deletePlaylist(id: created.id)
        let allPlaylists = try await appDB.fetchAllPlaylists()
        XCTAssertTrue(allPlaylists.isEmpty)

        let remainingJoinRows = try await appDB.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM playlist_tracks")
        }
        XCTAssertEqual(remainingJoinRows, 0)

        let remainingTracks = try await appDB.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracks")
        }
        XCTAssertEqual(remainingTracks, 3)
    }

    func testPlaylistMigrationV3DeduplicatesAndCreatesUniqueIndex() throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        let dbQueue = try DatabaseQueue(configuration: config)

        // Migrate up to v2 only, then insert duplicate playlist_tracks rows.
        try AppDatabase.migrator.migrate(dbQueue, upTo: "v2_library_folders_and_tls")

        let server = ServerProfile.synologyDS223Preset(
            primaryLANHost: "192.168.1.50",
            fallbackDDNSHost: "nas.synology.me",
            username: "music"
        )
        let track1 = Track(serverID: server.id, title: "A", artistName: "Art", duration: 100, filePath: "/a.flac")
        let track2 = Track(serverID: server.id, title: "B", artistName: "Art", duration: 200, filePath: "/b.flac")
        let playlist = Playlist(name: "Legacy", trackCount: 99, totalDuration: 0)

        try dbQueue.write { db in
            try server.insert(db)
            try track1.insert(db)
            try track2.insert(db)
            try playlist.insert(db)
            // Duplicate track1 at positions 0 and 2, track2 at position 1.
            try PlaylistTrack(playlistID: playlist.id, trackID: track1.id, position: 0).insert(db)
            try PlaylistTrack(playlistID: playlist.id, trackID: track2.id, position: 1).insert(db)
            try PlaylistTrack(playlistID: playlist.id, trackID: track1.id, position: 2).insert(db)
        }

        // Now run full AppDatabase migration (applies v3).
        _ = try AppDatabase(dbQueue)

        try dbQueue.read { db in
            let uniqueIndexExists = try Bool.fetchOne(
                db,
                sql: "SELECT COUNT(*) > 0 FROM sqlite_master WHERE type = 'index' AND name = 'idx_playlist_tracks_unique'"
            )
            XCTAssertEqual(uniqueIndexExists, true)

            let trackIDs = try String.fetchAll(
                db,
                sql: "SELECT track_id FROM playlist_tracks WHERE playlist_id = ? ORDER BY position ASC",
                arguments: [playlist.id.uuidString]
            )
            XCTAssertEqual(trackIDs, [track1.id.uuidString, track2.id.uuidString])

            let updatedPlaylist = try Playlist.fetchOne(db, key: playlist.id.uuidString)
            XCTAssertEqual(updatedPlaylist?.trackCount, 2)
            XCTAssertEqual(updatedPlaylist?.totalDuration ?? 0, 300, accuracy: 0.01)
        }
    }

    func testPlaylistExporterM3U8AndJSONFormatting() throws {
        let serverID = UUID()
        let tracks = [
            Track(
                serverID: serverID,
                title: "Blue\nRondo",
                artistName: "Dave Brubeck",
                albumTitle: "Time Out",
                duration: 404.6,
                filePath: "/Jazz/Time Out/01 Blue Rondo.flac",
                audioFormat: "FLAC",
                bitrate: 2450
            ),
            Track(
                serverID: serverID,
                title: "Take Five",
                artistName: "",
                albumTitle: nil,
                duration: 324,
                filePath: "/Jazz/Time Out/03 Take Five.mp3",
                audioFormat: "MP3",
                bitrate: 320
            )
        ]

        let m3u8 = PlaylistExporter.exportM3U8(name: "爵士/經典", tracks: tracks)
        let lines = m3u8.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(lines[0], "#EXTM3U")
        XCTAssertEqual(lines[1], "#PLAYLIST:爵士/經典")
        XCTAssertEqual(lines[2], "#EXTINF:405,Dave Brubeck - Blue Rondo")
        XCTAssertEqual(lines[3], "/Jazz/Time Out/01 Blue Rondo.flac")
        XCTAssertEqual(lines[4], "#EXTINF:324,Take Five")
        XCTAssertEqual(lines[5], "/Jazz/Time Out/03 Take Five.mp3")
        XCTAssertEqual(lines.last, "")

        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let jsonData = try PlaylistExporter.exportJSON(
            name: "爵士/經典",
            description: "晚間播放",
            tracks: tracks,
            exportedAt: fixedDate
        )
        let jsonText = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertTrue(jsonText.contains("/Jazz/Time Out/01 Blue Rondo.flac"))
        XCTAssertFalse(jsonText.contains("\\/Jazz"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ExportedPlaylistDocument.self, from: jsonData)
        XCTAssertEqual(decoded.name, "爵士/經典")
        XCTAssertEqual(decoded.description, "晚間播放")
        XCTAssertEqual(decoded.trackCount, 2)
        XCTAssertEqual(decoded.totalDuration, 728.6, accuracy: 0.01)
        XCTAssertEqual(decoded.tracks[0].title, "Blue\nRondo")
        XCTAssertEqual(decoded.tracks[0].artist, "Dave Brubeck")
        XCTAssertEqual(decoded.tracks[0].album, "Time Out")
        XCTAssertEqual(decoded.tracks[0].relativePath, "/Jazz/Time Out/01 Blue Rondo.flac")
        XCTAssertEqual(decoded.tracks[0].format, "FLAC")
        XCTAssertEqual(decoded.tracks[0].bitrate, 2450)
        XCTAssertEqual(decoded.tracks[1].format, "MP3")
        XCTAssertEqual(decoded.tracks[1].bitrate, 320)

        // Temp file writer sanity check.
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistExporterTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let m3u8URL = try PlaylistExporter.writeTemporaryFile(
            name: "爵士/經典:精選",
            tracks: tracks,
            format: .m3u8,
            baseDirectory: tempBase
        )
        XCTAssertEqual(m3u8URL.pathExtension, "m3u8")
        XCTAssertEqual(m3u8URL.deletingPathExtension().lastPathComponent, "爵士_經典_精選")
        let expectedSanitizedM3U8 = PlaylistExporter.exportM3U8(name: "爵士/經典:精選", tracks: tracks)
        XCTAssertEqual(try String(contentsOf: m3u8URL, encoding: .utf8), expectedSanitizedM3U8)

        let jsonURL = try PlaylistExporter.writeTemporaryFile(
            name: "///",
            tracks: tracks,
            format: .json,
            exportedAt: fixedDate,
            baseDirectory: tempBase
        )
        XCTAssertEqual(jsonURL.pathExtension, "json")
        XCTAssertEqual(jsonURL.deletingPathExtension().lastPathComponent, "___")
        XCTAssertEqual(PlaylistExporter.sanitizedFilename(for: " ... "), "playlist")
        let expectedSlashJSON = try PlaylistExporter.exportJSON(
            name: "///",
            tracks: tracks,
            exportedAt: fixedDate
        )
        XCTAssertEqual(try Data(contentsOf: jsonURL), expectedSlashJSON)
    }

    func testPlaylistReorderTracksPersistsOrderAndCompactsPositions() async throws {
        let appDB = try AppDatabase.makeInMemory()
        let server = ServerProfile.synologyDS223Preset(
            primaryLANHost: "192.168.1.50",
            fallbackDDNSHost: "nas.synology.me",
            username: "music"
        )
        let trackA = Track(serverID: server.id, title: "A", artistName: "Art", duration: 100, filePath: "/a.flac")
        let trackB = Track(serverID: server.id, title: "B", artistName: "Art", duration: 120, filePath: "/b.flac")
        let trackC = Track(serverID: server.id, title: "C", artistName: "Art", duration: 140, filePath: "/c.flac")
        let trackD = Track(serverID: server.id, title: "D", artistName: "Art", duration: 160, filePath: "/d.flac")

        try await appDB.dbWriter.write { db in
            try server.insert(db)
            try trackA.insert(db)
            try trackB.insert(db)
            try trackC.insert(db)
            try trackD.insert(db)
        }

        let created = try await appDB.createPlaylist(
            name: "Reorder Test",
            trackIDs: [trackA.id, trackB.id, trackC.id, trackD.id]
        )

        // Full reorder to [C, A, D, B]
        try await appDB.reorderTracks(
            inPlaylist: created.id,
            orderedTrackIDs: [trackC.id, trackA.id, trackD.id, trackB.id]
        )
        let reordered = try await appDB.fetchTracks(inPlaylist: created.id)
        XCTAssertEqual(reordered.map(\.id), [trackC.id, trackA.id, trackD.id, trackB.id])

        let positions = try await appDB.dbWriter.read { db in
            try Int.fetchAll(
                db,
                sql: "SELECT position FROM playlist_tracks WHERE playlist_id = ? ORDER BY position ASC",
                arguments: [created.id.uuidString]
            )
        }
        XCTAssertEqual(positions, [0, 1, 2, 3])

        // Partial reorder preserves omitted tracks at the end in their previous relative order.
        try await appDB.reorderTracks(
            inPlaylist: created.id,
            orderedTrackIDs: [trackD.id, trackB.id]
        )
        let afterPartial = try await appDB.fetchTracks(inPlaylist: created.id)
        XCTAssertEqual(afterPartial.map(\.id), [trackD.id, trackB.id, trackC.id, trackA.id])
    }
}

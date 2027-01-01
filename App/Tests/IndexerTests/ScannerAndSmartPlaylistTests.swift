import Core
import Foundation
import GRDB
import XCTest
@testable import Indexer

final class ScannerAndSmartPlaylistTests: XCTestCase {

    // MARK: - SynologyExclusionFilter Tests

    func testSynologyExclusionFilterSkipsSystemEntriesAndUnsupportedFiles() {
        let filter = SynologyExclusionFilter()

        // Excluded Synology / macOS entries
        XCTAssertTrue(filter.shouldExclude(name: "@eaDir"))
        XCTAssertTrue(filter.shouldExclude(name: "#recycle"))
        XCTAssertTrue(filter.shouldExclude(name: "@SynoResource"))
        XCTAssertTrue(filter.shouldExclude(name: "@tmp"))
        XCTAssertTrue(filter.shouldExclude(name: ".DS_Store"))
        XCTAssertTrue(filter.shouldExclude(name: "._track.flac"))
        XCTAssertTrue(filter.shouldExclude(path: "/music/Album/@eaDir/SYNOFILE_THUMB_M.jpg"))
        XCTAssertTrue(filter.shouldExclude(path: "/music/#recycle/01 Old.flac"))
        XCTAssertTrue(filter.shouldExclude(path: "/music/Album/._01 Song.flac"))

        // Supported audio extensions
        let supported = [
            "track.flac", "track.ALAC", "track.m4a", "track.wav",
            "track.aiff", "track.aif", "track.mp3", "track.aac",
            "track.opus", "track.ogg", "track.dsf", "track.dff"
        ]
        for file in supported {
            XCTAssertTrue(filter.isSupportedAudioFile(name: file), "Expected \(file) to be supported")
        }

        // Unsupported or excluded audio-like filenames
        XCTAssertFalse(filter.isSupportedAudioFile(name: "._track.flac"))
        XCTAssertFalse(filter.isSupportedAudioFile(name: "cover.jpg"))
        XCTAssertFalse(filter.isSupportedAudioFile(name: "lyrics.lrc"))
        XCTAssertFalse(filter.isSupportedAudioFile(name: "notes.txt"))
        XCTAssertFalse(filter.isSupportedAudioFile(path: "/music/@eaDir/track.flac"))
    }

    // MARK: - IncrementalLibraryScanner Tests

    func testIncrementalScannerAddedModifiedUnchangedAndDeleted() async throws {
        let db = try AppDatabase.makeInMemory()
        let server = ServerProfile.synologyDS223Preset(
            primaryLANHost: "192.168.1.50",
            basePath: "/music",
            username: "music"
        )
        try await db.dbWriter.write { database in
            try server.insert(database)
        }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = Date(timeIntervalSince1970: 1_700_001_000)

        let source = MockRemoteScanSource(directories: [
            "/music": [
                RemoteScanEntry(name: "@eaDir", path: "/music/@eaDir", isDirectory: true),
                RemoteScanEntry(name: "#recycle", path: "/music/#recycle", isDirectory: true),
                RemoteScanEntry(name: "._ghost.flac", path: "/music/._ghost.flac", isDirectory: false, size: 4096),
                RemoteScanEntry(name: "cover.jpg", path: "/music/cover.jpg", isDirectory: false, size: 2048),
                RemoteScanEntry(name: "AlbumA", path: "/music/AlbumA", isDirectory: true)
            ],
            "/music/AlbumA": [
                RemoteScanEntry(
                    name: "01 One.flac",
                    path: "/music/AlbumA/01 One.flac",
                    isDirectory: false,
                    size: 30_000_000,
                    modifiedAt: t0,
                    etag: "etag-1"
                ),
                RemoteScanEntry(
                    name: "02 Two.mp3",
                    path: "/music/AlbumA/02 Two.mp3",
                    isDirectory: false,
                    size: 8_000_000,
                    modifiedAt: t0,
                    etag: "etag-2"
                )
            ]
        ])

        let tagReader = MockAudioTagReader()
        let scanner = IncrementalLibraryScanner(
            profile: server,
            source: source,
            database: db,
            tagReader: tagReader
        )

        // 1. Initial scan: 2 tracks added, Synology entries skipped
        let firstResult = try await scanner.scan()
        XCTAssertEqual(firstResult.addedCount, 2)
        XCTAssertEqual(firstResult.updatedCount, 0)
        XCTAssertEqual(firstResult.skippedCount, 0)
        XCTAssertEqual(firstResult.deletedCount, 0)
        XCTAssertTrue(firstResult.failedPaths.isEmpty)

        // Mark track 01 as favorite with playCount = 7 to verify preservation on update
        try await db.dbWriter.write { database in
            try database.execute(
                sql: "UPDATE tracks SET is_favorite = 1, play_count = 7 WHERE file_path = ?",
                arguments: ["/music/AlbumA/01 One.flac"]
            )
        }

        // 2. Second scan: 01 One.flac modified (new etag & size), 02 Two.mp3 deleted, 03 Three.m4a added
        await source.setDirectories([
            "/music": [
                RemoteScanEntry(name: "AlbumA", path: "/music/AlbumA", isDirectory: true)
            ],
            "/music/AlbumA": [
                RemoteScanEntry(
                    name: "01 One.flac",
                    path: "/music/AlbumA/01 One.flac",
                    isDirectory: false,
                    size: 31_000_000,
                    modifiedAt: t1,
                    etag: "etag-1-v2"
                ),
                RemoteScanEntry(
                    name: "03 Three.m4a",
                    path: "/music/AlbumA/03 Three.m4a",
                    isDirectory: false,
                    size: 12_000_000,
                    modifiedAt: t1,
                    etag: "etag-3"
                )
            ]
        ])

        let secondResult = try await scanner.scan()
        XCTAssertEqual(secondResult.addedCount, 1)
        XCTAssertEqual(secondResult.updatedCount, 1)
        XCTAssertEqual(secondResult.skippedCount, 0)
        XCTAssertEqual(secondResult.deletedCount, 1)

        // 3. Third scan with no changes: all 2 tracks skipped
        let thirdResult = try await scanner.scan()
        XCTAssertEqual(thirdResult.addedCount, 0)
        XCTAssertEqual(thirdResult.updatedCount, 0)
        XCTAssertEqual(thirdResult.skippedCount, 2)
        XCTAssertEqual(thirdResult.deletedCount, 0)

        let storedTracks = try await db.dbWriter.read { database in
            try Track.order(Column("file_path").asc).fetchAll(database)
        }
        XCTAssertEqual(storedTracks.map(\.filePath), [
            "/music/AlbumA/01 One.flac",
            "/music/AlbumA/03 Three.m4a"
        ])
        XCTAssertEqual(storedTracks.first?.isFavorite, true)
        XCTAssertEqual(storedTracks.first?.playCount, 7)
        XCTAssertEqual(storedTracks.first?.remoteETag, "etag-1-v2")
    }

    func testScannerRespectsProtocolConcurrencyCaps() async throws {
        let db = try AppDatabase.makeInMemory()
        let webdav = ServerProfile(
            name: "WebDAV",
            protocolType: .webdav,
            primaryHost: "192.168.1.50",
            maxConcurrentConnections: 10
        )
        let ftp = ServerProfile(
            name: "FTP",
            protocolType: .ftp,
            primaryHost: "192.168.1.50",
            maxConcurrentConnections: 10
        )

        let source = MockRemoteScanSource(directories: [:])
        let webdavScanner = IncrementalLibraryScanner(profile: webdav, source: source, database: db)
        let ftpScanner = IncrementalLibraryScanner(profile: ftp, source: source, database: db)

        XCTAssertLessThanOrEqual(webdavScanner.maxConcurrentRequests, 4)
        XCTAssertLessThanOrEqual(ftpScanner.maxConcurrentRequests, 2)
    }

    // MARK: - SmartPlaylistQueryBuilder Tests

    func testSmartPlaylistQueryBuilderPredicatesAndSQLInjectionSafety() async throws {
        let db = try AppDatabase.makeInMemory()
        let server = ServerProfile.synologyDS223Preset(primaryLANHost: "192.168.1.50")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tenDaysAgo = now.addingTimeInterval(-10 * 86_400)
        let sixtyDaysAgo = now.addingTimeInterval(-60 * 86_400)

        let matchingTrack = Track(
            serverID: server.id,
            title: "晴天",
            artistName: "Jay Chou",
            genre: "Mandopop",
            filePath: "/Mandopop/01.flac",
            audioFormat: "FLAC",
            playCount: 8,
            addedAt: tenDaysAgo
        )
        let oldTrack = Track(
            serverID: server.id,
            title: "Old Song",
            artistName: "Jay Chou",
            genre: "Mandopop",
            filePath: "/Mandopop/02.flac",
            audioFormat: "FLAC",
            playCount: 10,
            addedAt: sixtyDaysAgo
        )
        let lowPlayMP3 = Track(
            serverID: server.id,
            title: "Pop Hit",
            artistName: "Artist B",
            genre: "Mandopop",
            filePath: "/Mandopop/03.mp3",
            audioFormat: "MP3",
            playCount: 2,
            addedAt: tenDaysAgo
        )

        try await db.dbWriter.write { database in
            try server.insert(database)
            try matchingTrack.insert(database)
            try oldTrack.insert(database)
            try lowPlayMP3.insert(database)
        }

        // genre == "Mandopop" AND playCount > 4 AND addedAt within 30 days AND codec == "FLAC"
        let rule = SmartPlaylistRule(
            name: "Recent Mandopop FLAC",
            matchMode: .all,
            conditions: [
                .init(field: .genre, op: .equals, value: .string("Mandopop")),
                .init(field: .playCount, op: .greaterThan, value: .int(4)),
                .init(field: .addedAt, op: .inLastDays, value: .int(30)),
                .init(field: .audioFormat, op: .equals, value: .string("FLAC"))
            ],
            sortBy: .playCount,
            sortOrder: .descending
        )

        let results = try await db.fetchTracks(for: rule, referenceDate: now)
        XCTAssertEqual(results.map(\.id), [matchingTrack.id])

        // SQL injection attempt in value must be bound as a literal parameter
        let injectionRule = SmartPlaylistRule(
            name: "Injection Test",
            matchMode: .all,
            conditions: [
                .init(field: .genre, op: .equals, value: .string("' OR '1'='1"))
            ]
        )
        let injectionResults = try await db.fetchTracks(for: injectionRule, referenceDate: now)
        XCTAssertTrue(injectionResults.isEmpty)

        // LIKE wildcard escaping in contains
        let wildcardRule = SmartPlaylistRule(
            name: "Wildcard Escape",
            matchMode: .all,
            conditions: [
                .init(field: .title, op: .contains, value: .string("%"))
            ]
        )
        let wildcardResults = try await db.fetchTracks(for: wildcardRule, referenceDate: now)
        XCTAssertTrue(wildcardResults.isEmpty)
    }

    func testIncrementalScannerAggregatesAlbumsAndArtistsAcrossMultipleFolders() async throws {
        let db = try AppDatabase.makeInMemory()
        let server = ServerProfile(
            name: "MultiFolder NAS",
            protocolType: .webdav,
            primaryHost: "111.185.72.10",
            port: 5006,
            useTLS: true,
            allowSelfSignedForHost: true,
            basePath: "/music",
            libraryFolders: [
                LibraryFolder(path: "/music", kind: .music),
                LibraryFolder(path: "/audiobooks", kind: .audiobook)
            ]
        )
        try await db.dbWriter.write { database in
            try server.insert(database)
        }

        let source = MockRemoteScanSource(directories: [
            "/music": [
                RemoteScanEntry(name: "01 One.flac", path: "/music/01 One.flac", isDirectory: false, size: 1024)
            ],
            "/audiobooks": [
                RemoteScanEntry(name: "02 Two.mp3", path: "/audiobooks/02 Two.mp3", isDirectory: false, size: 2048)
            ]
        ])

        let scanner = IncrementalLibraryScanner(
            profile: server,
            source: source,
            database: db,
            tagReader: MockAudioTagReader()
        )
        let result = try await scanner.scan()
        XCTAssertEqual(result.addedCount, 2)

        try await db.dbWriter.read { database in
            let albums = try Album.fetchAll(database)
            let artists = try Artist.fetchAll(database)
            let tracks = try Track.fetchAll(database)

            XCTAssertEqual(albums.count, 1)
            XCTAssertEqual(albums.first?.trackCount, 2)
            XCTAssertNotNil(albums.first?.artworkHash)
            XCTAssertEqual(artists.count, 1)
            XCTAssertEqual(artists.first?.albumCount, 1)
            XCTAssertEqual(artists.first?.trackCount, 2)
            XCTAssertTrue(tracks.allSatisfy { $0.albumID == albums.first?.id })
            XCTAssertTrue(tracks.allSatisfy { $0.artistID == artists.first?.id })
        }
    }

    func testIncrementalScannerFlushesBatchesAndPassesSidecarEntries() async throws {
        let db = try AppDatabase.makeInMemory()
        let server = ServerProfile(
            name: "Fast SMB",
            protocolType: .smb,
            primaryHost: "192.168.1.10",
            port: 445,
            useTLS: false,
            basePath: "/music"
        )
        try await db.dbWriter.write { database in
            try server.insert(database)
        }

        var entries: [RemoteScanEntry] = [
            RemoteScanEntry(name: "cover.jpg", path: "/music/cover.jpg", isDirectory: false, size: 4096)
        ]
        for idx in 1...22 {
            let name = String(format: "%02d Track.flac", idx)
            entries.append(RemoteScanEntry(name: name, path: "/music/\(name)", isDirectory: false, size: 1024))
        }

        let source = MockRemoteScanSource(directories: ["/music": entries])
        let batchCounts = BatchCounter()
        let sidecarRecorder = SidecarRecorder()
        let reader = SidecarCapturingTagReader(recorder: sidecarRecorder)

        let scanner = IncrementalLibraryScanner(
            profile: server,
            source: source,
            database: db,
            tagReader: reader,
            onBatchPersisted: {
                let count = (try? await db.dbWriter.read { try Track.fetchCount($0) }) ?? 0
                await batchCounts.record(count)
            }
        )

        let result = try await scanner.scan()
        XCTAssertEqual(result.addedCount, 22)

        let recordedCounts = await batchCounts.counts
        XCTAssertGreaterThanOrEqual(recordedCounts.count, 2, "Expected incremental batch flushes during scan")
        XCTAssertEqual(recordedCounts.last, 22)
        XCTAssertTrue(recordedCounts.first! < 22, "First batch should flush before all 22 tracks finish")

        let sawCover = await sidecarRecorder.sawSidecarNamed("cover.jpg")
        XCTAssertTrue(sawCover, "Scanner should pass folder sidecar artwork entries to tag reader")
    }

    func testRebuildAlbumsMergesCompilationsWithoutCollidingDistinctAlbums() async throws {
        let db = try AppDatabase.makeInMemory()
        let server = ServerProfile(
            name: "Synology",
            protocolType: .webdav,
            primaryHost: "192.168.1.50",
            port: 5006,
            useTLS: true,
            basePath: "/music"
        )

        let tracks = [
            // Compilation in same folder (no albumArtist)
            Track(
                serverID: server.id,
                title: "負けないで",
                artistName: "ZARD",
                albumArtistName: nil,
                albumTitle: "年終日劇",
                filePath: "/music/年終日劇/01 ZARD.m4a",
                audioFormat: "AAC"
            ),
            Track(
                serverID: server.id,
                title: "世界が終るまでは…",
                artistName: "WANDS",
                albumArtistName: nil,
                albumTitle: "年終日劇",
                filePath: "/music/年終日劇/02 WANDS.m4a",
                audioFormat: "AAC"
            ),
            // Multi-disc compilation subfolders with per-track albumArtist
            Track(
                serverID: server.id,
                title: "True Love",
                artistName: "藤井フミヤ",
                albumArtistName: "藤井フミヤ",
                albumTitle: "年終日劇",
                filePath: "/music/年終日劇/CD2/03 True Love.m4a",
                audioFormat: "AAC"
            ),
            // Two unrelated artists with identical album title in separate folders
            Track(
                serverID: server.id,
                title: "Bohemian Rhapsody",
                artistName: "Queen",
                albumArtistName: "Queen",
                albumTitle: "Greatest Hits",
                filePath: "/music/Queen/Greatest Hits/01.mp3",
                audioFormat: "MP3"
            ),
            Track(
                serverID: server.id,
                title: "Dancing Queen",
                artistName: "ABBA",
                albumArtistName: "ABBA",
                albumTitle: "Greatest Hits",
                filePath: "/music/ABBA/Greatest Hits/01.mp3",
                audioFormat: "MP3"
            )
        ]

        try await db.dbWriter.write { database in
            try server.insert(database)
            for track in tracks {
                try track.insert(database)
            }
            try IncrementalLibraryScanner.rebuildAlbumsAndArtists(in: database)
        }

        try await db.dbWriter.read { database in
            let albums = try Album.fetchAll(database)
            let compAlbums = albums.filter { $0.title == "年終日劇" }
            XCTAssertEqual(compAlbums.count, 1, "Compilation tracks sharing album title/folder should merge into one album")
            XCTAssertEqual(compAlbums.first?.trackCount, 3)
            XCTAssertEqual(compAlbums.first?.albumArtist, "合輯")
            XCTAssertNil(compAlbums.first?.artistID)

            let greatestHits = albums.filter { $0.title == "Greatest Hits" }
            XCTAssertEqual(greatestHits.count, 2, "Distinct artists in separate folders must keep separate Greatest Hits albums")

            // Individual track artist links must stay intact so artist pages still show their songs/compilations
            let zard = try Artist.filter(Column("name") == "ZARD").fetchOne(database)
            XCTAssertNotNil(zard)
            let zardTrack = try Track.filter(Column("title") == "負けないで").fetchOne(database)
            XCTAssertEqual(zardTrack?.artistID, zard?.id)
            XCTAssertEqual(zardTrack?.albumID, compAlbums.first?.id)
        }
    }

    func testSelfTitledAlbumsStaySeparateAcrossIncrementalBatches() async throws {
        let db = try AppDatabase.makeInMemory()
        let server = ServerProfile(
            name: "Synology",
            protocolType: .webdav,
            primaryHost: "192.168.1.50",
            port: 5006,
            useTLS: true,
            basePath: "/music"
        )

        // Batch 1: only Coco Lee's 同名專輯 exists
        try await db.dbWriter.write { database in
            try server.insert(database)
            try Track(
                serverID: server.id,
                title: "愛我久一點",
                artistName: "李玟",
                albumArtistName: "李玟",
                albumTitle: "同名專輯",
                filePath: "/music/李玟/同名專輯/01 愛我久一點.m4a",
                audioFormat: "AAC"
            ).insert(database)
            try IncrementalLibraryScanner.rebuildAlbumsAndArtists(in: database)
        }

        // Batch 2: A-Lin & Elva Hsiao's 同名專輯 arrive (including nil albumArtist and even same folder)
        try await db.dbWriter.write { database in
            try Track(
                serverID: server.id,
                title: "未單身",
                artistName: "A-Lin",
                albumArtistName: nil,
                albumTitle: "同名專輯",
                filePath: "/music/A-Lin/同名專輯/01 未單身.m4a",
                audioFormat: "AAC"
            ).insert(database)
            try Track(
                serverID: server.id,
                title: "沒有人",
                artistName: "蕭亞軒",
                albumArtistName: "蕭亞軒",
                albumTitle: "同名專輯",
                filePath: "/music/李玟/同名專輯/02 沒有人.m4a",
                audioFormat: "AAC"
            ).insert(database)
            try IncrementalLibraryScanner.rebuildAlbumsAndArtists(in: database)
        }

        try await db.dbWriter.read { database in
            let selfTitled = try Album.filter(Column("title") == "同名專輯").fetchAll(database)
            XCTAssertEqual(selfTitled.count, 3, "Self-titled albums by different artists must stay separate")
            XCTAssertEqual(Set(selfTitled.map(\.albumArtist)), Set(["李玟", "A-Lin", "蕭亞軒"]))
            XCTAssertEqual(Set(selfTitled.compactMap(\.artworkHash)).count, 3, "Each artist's self-titled album must keep its own artwork hash")
        }
    }
}

private actor BatchCounter {
    private(set) var counts: [Int] = []
    func record(_ count: Int) { counts.append(count) }
}

private actor SidecarRecorder {
    private var seenNames: Set<String> = []
    func record(_ names: [String]) { seenNames.formUnion(names) }
    func sawSidecarNamed(_ name: String) -> Bool { seenNames.contains(name) }
}

private struct SidecarCapturingTagReader: AudioTagReading {
    let recorder: SidecarRecorder

    func readTags(
        path: String,
        fileSize: Int64?,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        ScannedAudioMetadata(title: (path as NSString).lastPathComponent, audioFormat: "FLAC")
    }

    func readTags(
        path: String,
        fileSize: Int64?,
        directoryEntries: [RemoteScanEntry],
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        await recorder.record(directoryEntries.map(\.name))
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return ScannedAudioMetadata(
            title: name,
            artist: "Test Artist",
            album: "Test Album",
            audioFormat: "FLAC"
        )
    }
}

// MARK: - Test Doubles

private actor MockRemoteScanSource: RemoteScanSource {
    private var directories: [String: [RemoteScanEntry]]

    init(directories: [String: [RemoteScanEntry]]) {
        self.directories = directories
    }

    func setDirectories(_ directories: [String: [RemoteScanEntry]]) {
        self.directories = directories
    }

    func listDirectory(path: String) async throws -> [RemoteScanEntry] {
        directories[path] ?? []
    }

    func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        Data()
    }
}

private struct MockAudioTagReader: AudioTagReading {
    func readTags(
        path: String,
        fileSize: Int64?,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        let fileName = (path as NSString).lastPathComponent
        let title = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension.uppercased()
        return ScannedAudioMetadata(
            title: title,
            artist: "Test Artist",
            album: "Test Album",
            audioFormat: ext
        )
    }
}

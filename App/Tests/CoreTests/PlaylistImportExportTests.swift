import Foundation
import XCTest
@testable import Core

final class PlaylistImportExportTests: XCTestCase {
    func testExportAndImportJSONRoundTripPreservesUnicode() throws {
        let serverID = UUID()
        let tracks = [
            Track(
                serverID: serverID,
                title: "つぐない",
                artistName: "テレサ・テン",
                albumTitle: "ベスト",
                duration: 231.2,
                filePath: "/music/鄧麗君/つぐない.m4a",
                audioFormat: "AAC",
                bitrate: 256
            ),
            Track(
                serverID: serverID,
                title: "My Heart Will Go On",
                artistName: "Celine Dion",
                albumTitle: "Diamond Love the Song",
                duration: 283.0,
                filePath: "/music/Celine/my_heart.mp3",
                audioFormat: "MP3",
                bitrate: 320
            )
        ]

        let jsonData = try PlaylistExporter.exportJSON(
            name: "精選最愛",
            description: "夜聽歌單",
            tracks: tracks
        )

        let imported = try PlaylistExporter.parse(
            data: jsonData,
            fileExtension: "json",
            fallbackName: "Fallback"
        )

        XCTAssertEqual(imported.name, "精選最愛")
        XCTAssertEqual(imported.description, "夜聽歌單")
        XCTAssertEqual(imported.tracks.count, 2)
        XCTAssertEqual(imported.tracks[0].title, "つぐない")
        XCTAssertEqual(imported.tracks[0].artist, "テレサ・テン")
        XCTAssertEqual(imported.tracks[0].relativePath, "/music/鄧麗君/つぐない.m4a")
        XCTAssertEqual(imported.tracks[1].title, "My Heart Will Go On")
        XCTAssertEqual(imported.tracks[1].artist, "Celine Dion")
    }

    func testExportAndImportM3U8RoundTrip() throws {
        let serverID = UUID()
        let tracks = [
            Track(
                serverID: serverID,
                title: "Tension",
                artistName: "Kylie Minogue",
                duration: 215.0,
                filePath: "/music/Kylie/Tension.m4a",
                audioFormat: "AAC"
            )
        ]

        let m3u8 = PlaylistExporter.exportM3U8(name: "Dance Mix", tracks: tracks)
        let imported = try PlaylistExporter.parse(
            data: Data(m3u8.utf8),
            fileExtension: "m3u8",
            fallbackName: "Fallback"
        )

        XCTAssertEqual(imported.name, "Dance Mix")
        XCTAssertEqual(imported.tracks.count, 1)
        XCTAssertEqual(imported.tracks[0].artist, "Kylie Minogue")
        XCTAssertEqual(imported.tracks[0].title, "Tension")
        XCTAssertEqual(imported.tracks[0].relativePath, "/music/Kylie/Tension.m4a")
    }
}

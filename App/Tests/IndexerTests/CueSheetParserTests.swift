import Core
import CoreFoundation
import Foundation
import GRDB
import RemoteProviders
import XCTest
@testable import Indexer

final class CueSheetParserTests: XCTestCase {
    func testParseSingleImageCueSheetAndSkipDataTrack() {
        let cueText = """
            REM GENRE "Jazz"
            REM DATE 1959
            PERFORMER "Dave Brubeck Quartet"
            TITLE "Time Out"
            FILE "Time Out.flac" WAVE
              TRACK 01 AUDIO
                TITLE "Blue Rondo a la Turk"
                PERFORMER "Dave Brubeck"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "Strange Meadow Lark"
                INDEX 00 06:44:15
                INDEX 01 06:46:00
              TRACK 03 AUDIO
                TITLE "Take Five"
                INDEX 01 12:12:30
              TRACK 04 MODE1/2352
                TITLE "Bonus Data"
                INDEX 01 18:00:00
            """

        let sheet = CueSheetParser.parse(text: cueText)
        XCTAssertNotNil(sheet)
        XCTAssertEqual(sheet?.performer, "Dave Brubeck Quartet")
        XCTAssertEqual(sheet?.title, "Time Out")
        XCTAssertEqual(sheet?.genre, "Jazz")
        XCTAssertEqual(sheet?.year, 1959)
        XCTAssertEqual(sheet?.referencedFiles, ["Time Out.flac"])
        XCTAssertEqual(sheet?.tracks.count, 3)

        let t1 = sheet!.tracks[0]
        XCTAssertEqual(t1.trackNumber, 1)
        XCTAssertEqual(t1.title, "Blue Rondo a la Turk")
        XCTAssertEqual(t1.performer, "Dave Brubeck")
        XCTAssertEqual(t1.startTime, 0, accuracy: 0.001)
        XCTAssertEqual(t1.endTime ?? 0, 406.0, accuracy: 0.001)
        XCTAssertEqual(t1.duration ?? 0, 406.0, accuracy: 0.001)

        let t2 = sheet!.tracks[1]
        XCTAssertEqual(t2.trackNumber, 2)
        XCTAssertEqual(t2.startTime, 406.0, accuracy: 0.001)
        XCTAssertEqual(t2.pregapStartTime ?? 0, 404.2, accuracy: 0.001)
        XCTAssertEqual(t2.endTime ?? 0, 732.4, accuracy: 0.001)

        let t3 = sheet!.tracks[2]
        XCTAssertEqual(t3.trackNumber, 3)
        XCTAssertEqual(t3.startTime, 732.4, accuracy: 0.001)
        XCTAssertNil(t3.endTime)
    }

    func testDecodeBig5CueSheet() {
        let content = """
            PERFORMER "鄧麗君"
            TITLE "淡淡幽情"
            FILE "album.ape" WAVE
              TRACK 01 AUDIO
                TITLE "獨上西樓"
                INDEX 01 00:00:00
            """
        let big5Encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            )
        )
        let big5Data = content.data(using: big5Encoding)!
        let sheet = CueSheetParser.parse(data: big5Data)
        XCTAssertEqual(sheet?.performer, "鄧麗君")
        XCTAssertEqual(sheet?.title, "淡淡幽情")
        XCTAssertEqual(sheet?.tracks.first?.title, "獨上西樓")
    }

    func testResolveImageEntrySupportsStemFallback() {
        let entries = [
            RemoteScanEntry(name: "album.flac", path: "/Music/Album/album.flac", isDirectory: false, size: 300_000_000),
            RemoteScanEntry(name: "album.cue", path: "/Music/Album/album.cue", isDirectory: false, size: 1024),
            RemoteScanEntry(name: "front_scan.jpg", path: "/Music/Album/front_scan.jpg", isDirectory: false, size: 512_000)
        ]

        // CUE references `.wav`, actual file on NAS was converted to `.flac`.
        let resolved = CueSheetParser.resolveImageEntry(referencedFileName: "Album.wav", in: entries)
        XCTAssertEqual(resolved?.path, "/Music/Album/album.flac")

        // Artwork fallback picks `front_scan.jpg` when no standard cover.jpg/folder.jpg exists.
        let fileEntries = entries.map {
            RemoteFileEntry(name: $0.name, path: $0.path, isDirectory: $0.isDirectory, size: $0.size)
        }
        XCTAssertNil(ArtworkCache.findSidecarArtwork(in: fileEntries, allowAnyImageFallback: false))
        XCTAssertEqual(
            ArtworkCache.findSidecarArtwork(in: fileEntries, allowAnyImageFallback: true)?.name,
            "front_scan.jpg"
        )
    }

    func testParseWAVAndAPEHeaders() {
        // Minimal RIFF/WAVE header (44.1 kHz, 16-bit, stereo, 10 seconds = 1,764,000 data bytes)
        var wav = Data()
        wav.append(contentsOf: Array("RIFF".utf8))
        wav.append(contentsOf: [0, 0, 0, 0])
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8))
        wav.append(contentsOf: [16, 0, 0, 0]) // chunk size 16
        wav.append(contentsOf: [1, 0]) // PCM
        wav.append(contentsOf: [2, 0]) // 2 channels
        wav.append(contentsOf: [0x44, 0xAC, 0x00, 0x00]) // 44100 Hz
        wav.append(contentsOf: [0x10, 0xB1, 0x02, 0x00]) // 176400 byteRate
        wav.append(contentsOf: [4, 0]) // blockAlign
        wav.append(contentsOf: [16, 0]) // 16-bit
        wav.append(contentsOf: Array("data".utf8))
        let dataBytes: UInt32 = 1_764_000
        wav.append(contentsOf: [
            UInt8(dataBytes & 0xFF),
            UInt8((dataBytes >> 8) & 0xFF),
            UInt8((dataBytes >> 16) & 0xFF),
            UInt8((dataBytes >> 24) & 0xFF)
        ])

        let wavMeta = HeaderOnlyTagReader.parseWAV(headerData: wav, fileSize: 1_764_044)
        XCTAssertEqual(wavMeta.codec, "WAV")
        XCTAssertEqual(wavMeta.sampleRate, 44_100)
        XCTAssertEqual(wavMeta.bitDepth, 16)
        XCTAssertEqual(wavMeta.channels, 2)
        XCTAssertEqual(wavMeta.duration ?? 0, 10.0, accuracy: 0.01)

        // Minimal Monkey's Audio v3.99 descriptor + header (44.1 kHz, 16-bit, stereo, 10 frames * 73728 blocks)
        var ape = Data(repeating: 0, count: 76)
        ape[0] = 0x4D; ape[1] = 0x41; ape[2] = 0x43; ape[3] = 0x20 // "MAC "
        ape[4] = 0x96; ape[5] = 0x0F // version 3990
        ape[8] = 52 // descriptorBytes = 52
        // headerStart = 52
        let bpf: UInt32 = 73_728
        let ffb: UInt32 = 73_728
        let tf: UInt32 = 10
        let sr: UInt32 = 44_100
        func writeU32(_ val: UInt32, at idx: Int) {
            ape[idx] = UInt8(val & 0xFF)
            ape[idx + 1] = UInt8((val >> 8) & 0xFF)
            ape[idx + 2] = UInt8((val >> 16) & 0xFF)
            ape[idx + 3] = UInt8((val >> 24) & 0xFF)
        }
        writeU32(bpf, at: 56)
        writeU32(ffb, at: 60)
        writeU32(tf, at: 64)
        ape[68] = 16; ape[69] = 0 // 16-bit
        ape[70] = 2; ape[71] = 0  // 2 channels
        writeU32(sr, at: 72)

        let apeMeta = HeaderOnlyTagReader.parseAPE(headerData: ape, fileSize: 10_000_000)
        XCTAssertEqual(apeMeta.codec, "APE")
        XCTAssertEqual(apeMeta.sampleRate, 44_100)
        XCTAssertEqual(apeMeta.bitDepth, 16)
        XCTAssertEqual(apeMeta.channels, 2)
        XCTAssertEqual(apeMeta.duration ?? 0, Double(10 * 73_728) / 44_100.0, accuracy: 0.01)
    }

    func testScannerSplitsCueAndSuppressesWholeImageFile() async throws {
        let appDB = try AppDatabase.makeInMemory()
        let server = ServerProfile.synologyDS223Preset(
            primaryLANHost: "192.168.1.50",
            fallbackDDNSHost: "nas.synology.me",
            username: "music",
            basePath: "/Music"
        )
        try await appDB.dbWriter.write { db in
            try server.insert(db)
        }

        // Pre-seed a standalone whole-image track simulating an older scan before CUE support.
        let legacyWholeTrack = Track(
            serverID: server.id,
            title: "album",
            artistName: "Unknown Artist",
            duration: 600,
            filePath: "/Music/Album/album.flac",
            fileSize: 250_000_000,
            audioFormat: "FLAC"
        )
        try await appDB.dbWriter.write { db in
            try legacyWholeTrack.insert(db)
        }

        let cueText = """
            PERFORMER "Test Artist"
            TITLE "Test CUE Album"
            FILE "album.flac" WAVE
              TRACK 01 AUDIO
                TITLE "Opening"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                TITLE "Middle"
                INDEX 01 03:00:00
              TRACK 03 AUDIO
                TITLE "Finale"
                INDEX 01 06:30:00
            """

        let mockSource = MockCueScanSource(
            directories: [
                "/Music": [
                    RemoteScanEntry(name: "Album", path: "/Music/Album", isDirectory: true)
                ],
                "/Music/Album": [
                    RemoteScanEntry(name: "album.cue", path: "/Music/Album/album.cue", isDirectory: false, size: Int64(cueText.utf8.count), etag: "cue-v1"),
                    RemoteScanEntry(name: "album.flac", path: "/Music/Album/album.flac", isDirectory: false, size: 250_000_000, etag: "flac-v1"),
                    RemoteScanEntry(name: "cover.jpg", path: "/Music/Album/cover.jpg", isDirectory: false, size: 120_000)
                ]
            ],
            fileData: [
                "/Music/Album/album.cue": Data(cueText.utf8)
            ]
        )

        let scanner = IncrementalLibraryScanner(
            profile: server,
            source: mockSource,
            database: appDB,
            tagReader: StubImageTagReader()
        )
        let result = try await scanner.scan()
        XCTAssertEqual(result.addedCount, 3)
        XCTAssertEqual(result.deletedCount, 1) // legacy standalone whole-image track removed

        let savedTracks = try await appDB.dbWriter.read { db in
            try Track.order(Column("cue_track_number").asc).fetchAll(db)
        }
        XCTAssertEqual(savedTracks.count, 3)
        XCTAssertEqual(savedTracks.map(\.title), ["Opening", "Middle", "Finale"])
        XCTAssertTrue(savedTracks.allSatisfy { $0.filePath == "/Music/Album/album.flac" })
        XCTAssertTrue(savedTracks.allSatisfy { $0.isCueTrack })
        XCTAssertEqual(savedTracks[0].duration, 180, accuracy: 0.01)
        XCTAssertEqual(savedTracks[1].duration, 210, accuracy: 0.01)
        XCTAssertEqual(savedTracks[2].duration, 210, accuracy: 0.01) // 600 - 390
    }
}

private struct MockCueScanSource: RemoteScanSource {
    let directories: [String: [RemoteScanEntry]]
    let fileData: [String: Data]

    func listDirectory(path: String) async throws -> [RemoteScanEntry] {
        directories[path] ?? []
    }

    func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        guard let data = fileData[path] else { return Data() }
        let start = min(Int(max(0, offset)), data.count)
        let end = min(start + max(0, length), data.count)
        return data[start..<end]
    }
}

private struct StubImageTagReader: AudioTagReading {
    func readTags(
        path: String,
        fileSize: Int64?,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> ScannedAudioMetadata {
        ScannedAudioMetadata(
            duration: 600,
            audioFormat: "FLAC",
            bitrate: 920,
            sampleRate: 44_100,
            bitDepth: 16,
            channels: 2
        )
    }
}

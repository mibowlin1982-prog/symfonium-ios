import Core
import Foundation
import XCTest
@testable import Indexer

final class MetadataAndLyricsTests: XCTestCase {

    // MARK: - LRCParser Tests

    func testLRCParserMultiTimestampAndSorting() {
        let lrc = """
        [ti:Sample Song]
        [ar:Test Artist]
        [01:05.20][00:12.34]Chorus line
        [00:05.00]Intro line
        [00:30.500]Verse line
        """

        let parsed = LRCParser.parse(text: lrc, source: .lrcSidecar)
        XCTAssertTrue(parsed.isSynced)
        XCTAssertEqual(parsed.source, .lrcSidecar)
        XCTAssertEqual(parsed.lines.count, 4)

        XCTAssertEqual(parsed.lines[0].timestamp, 5.0, accuracy: 0.001)
        XCTAssertEqual(parsed.lines[0].text, "Intro line")

        XCTAssertEqual(parsed.lines[1].timestamp, 12.34, accuracy: 0.001)
        XCTAssertEqual(parsed.lines[1].text, "Chorus line")

        XCTAssertEqual(parsed.lines[2].timestamp, 30.5, accuracy: 0.001)
        XCTAssertEqual(parsed.lines[2].text, "Verse line")

        XCTAssertEqual(parsed.lines[3].timestamp, 65.20, accuracy: 0.001)
        XCTAssertEqual(parsed.lines[3].text, "Chorus line")
    }

    func testLRCParserOffsetTagPositiveAndNegative() {
        let lrcPositive = """
        [offset:+500]
        [00:10.00]Line A
        """
        let parsedPositive = LRCParser.parse(text: lrcPositive)
        XCTAssertEqual(parsedPositive.offsetMilliseconds, 500)
        XCTAssertEqual(parsedPositive.lines.count, 1)
        XCTAssertEqual(parsedPositive.lines[0].timestamp, 10.5, accuracy: 0.001)

        let lrcNegative = """
        [offset:-2500]
        [00:01.00]Clamped to zero
        [00:05.00]Shifted back
        """
        let parsedNegative = LRCParser.parse(text: lrcNegative)
        XCTAssertEqual(parsedNegative.offsetMilliseconds, -2500)
        XCTAssertEqual(parsedNegative.lines[0].timestamp, 0.0, accuracy: 0.001)
        XCTAssertEqual(parsedNegative.lines[1].timestamp, 2.5, accuracy: 0.001)
    }

    func testLRCParserUTF8Big5AndShiftJISEncodingFallback() {
        // 1. UTF-8 with BOM
        let utf8Text = "[00:01.00]晴天 - 周杰倫\n"
        var bomData = Data([0xEF, 0xBB, 0xBF])
        bomData.append(Data(utf8Text.utf8))
        let parsedUTF8 = LRCParser.parse(data: bomData)
        XCTAssertEqual(parsedUTF8?.lines.first?.text, "晴天 - 周杰倫")

        // 2. Shift-JIS
        let jpText = "[00:02.00]桜の季節\n"
        if let shiftJISData = jpText.data(using: .shiftJIS) {
            let parsedSJIS = LRCParser.parse(data: shiftJISData)
            XCTAssertEqual(parsedSJIS?.lines.first?.text, "桜の季節")
        }

        // 3. Big5
        #if canImport(CoreFoundation)
        let big5Encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            )
        )
        let tcText = "[00:03.00]繁體中文歌詞測試\n"
        if let big5Data = tcText.data(using: big5Encoding) {
            let parsedBig5 = LRCParser.parse(data: big5Data)
            XCTAssertEqual(parsedBig5?.lines.first?.text, "繁體中文歌詞測試")
        }
        #endif
    }

    func testLRCParserNFCAndNFDUnicodeMatchingAndPriority() async {
        // Japanese dakuten "が" differs between NFC (U+304C) and NFD (U+304B U+3099)
        let audioNameNFD = "がっこう".decomposedStringWithCanonicalMapping + ".flac"
        let lrcNameNFC = "がっこう".precomposedStringWithCanonicalMapping + ".lrc"
        let txtNameNFC = "がっこう".precomposedStringWithCanonicalMapping + ".txt"

        let entries = [
            RemoteFileEntry(name: txtNameNFC, path: "/music/\(txtNameNFC)", isDirectory: false, size: 64),
            RemoteFileEntry(name: lrcNameNFC, path: "/music/\(lrcNameNFC)", isDirectory: false, size: 128)
        ]

        let lrcBytes = Data("[00:04.50]Synced line\n".utf8)
        let txtBytes = Data("Plain text line\n".utf8)
        let mockProvider = MockRangeRemoteProvider(files: [
            "/music/\(lrcNameNFC)": lrcBytes,
            "/music/\(txtNameNFC)": txtBytes
        ])

        // Priority 1: Embedded wins over sidecars
        let embeddedResult = await LRCParser.resolveLyrics(
            audioPath: "/music/\(audioNameNFD)",
            embeddedLyrics: "[00:01.00]Embedded line",
            directoryEntries: entries,
            provider: mockProvider
        )
        XCTAssertEqual(embeddedResult?.source, .embedded)
        XCTAssertEqual(embeddedResult?.lines.first?.text, "Embedded line")

        // Priority 2: .lrc sidecar wins over .txt sidecar with NFD/NFC matching
        let lrcResult = await LRCParser.resolveLyrics(
            audioPath: "/music/\(audioNameNFD)",
            embeddedLyrics: nil,
            directoryEntries: entries,
            provider: mockProvider
        )
        XCTAssertEqual(lrcResult?.source, .lrcSidecar)
        XCTAssertTrue(lrcResult?.isSynced == true)
        XCTAssertEqual(lrcResult?.lines.first?.text, "Synced line")

        // Priority 3: .txt sidecar when .lrc is absent
        let txtOnlyResult = await LRCParser.resolveLyrics(
            audioPath: "/music/\(audioNameNFD)",
            embeddedLyrics: nil,
            directoryEntries: [entries[0]],
            provider: mockProvider
        )
        XCTAssertEqual(txtOnlyResult?.source, .txtSidecar)
        XCTAssertFalse(txtOnlyResult?.isSynced ?? true)
        XCTAssertEqual(txtOnlyResult?.lines.first?.text, "Plain text line")
    }

    // MARK: - HeaderOnlyTagReader Tests

    func testHeaderOnlyTagReaderFLACByteRangeWithoutFullDownload() async throws {
        let fakeCoverBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let flacHeader = Self.makeSyntheticFLACHeader(
            sampleRate: 96_000,
            channels: 2,
            bitDepth: 24,
            totalSamples: 96_000 * 240, // 240 seconds
            comments: [
                "TITLE=稻香",
                "ARTIST=周杰倫",
                "ALBUMARTIST=Jay Chou",
                "ALBUM=魔杰座",
                "TRACKNUMBER=11/11",
                "DISCNUMBER=1",
                "DATE=2008-10-15",
                "GENRE=Mandopop",
                "REPLAYGAIN_TRACK_GAIN=-6.42 dB",
                "REPLAYGAIN_ALBUM_GAIN=-7.10 dB"
            ],
            pictureData: fakeCoverBytes
        )

        // Simulate a 50 MB remote FLAC file where only the first 128 KB is requested.
        let simulatedFileSize: Int64 = 50 * 1024 * 1024
        var backing = flacHeader
        backing.append(Data(repeating: 0xAA, count: max(0, 128 * 1024 - flacHeader.count)))

        let provider = MockRangeRemoteProvider(
            files: ["/music/song.flac": backing],
            reportedSizes: ["/music/song.flac": simulatedFileSize]
        )

        let reader = HeaderOnlyTagReader(headerReadSize: 128 * 1024)
        let tags = try await reader.readTags(path: "/music/song.flac", fileSize: simulatedFileSize, provider: provider)

        XCTAssertEqual(tags.codec, "FLAC")
        XCTAssertEqual(tags.title, "稻香")
        XCTAssertEqual(tags.artist, "周杰倫")
        XCTAssertEqual(tags.albumArtist, "Jay Chou")
        XCTAssertEqual(tags.album, "魔杰座")
        XCTAssertEqual(tags.trackNumber, 11)
        XCTAssertEqual(tags.discNumber, 1)
        XCTAssertEqual(tags.year, 2008)
        XCTAssertEqual(tags.genre, "Mandopop")
        XCTAssertEqual(tags.sampleRate, 96_000)
        XCTAssertEqual(tags.bitDepth, 24)
        XCTAssertEqual(tags.channels, 2)
        XCTAssertEqual(tags.duration ?? 0, 240.0, accuracy: 0.01)
        XCTAssertEqual(tags.replayGainTrackDB ?? 0, -6.42, accuracy: 0.001)
        XCTAssertEqual(tags.replayGainAlbumDB ?? 0, -7.10, accuracy: 0.001)
        XCTAssertEqual(tags.coverArtData, fakeCoverBytes)
        XCTAssertNotNil(tags.coverArtRange)

        // Verify zero full-file downloads: only 1 range read of 128 KB.
        let recorded = await provider.recordedRanges
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded[0].offset, 0)
        XCTAssertEqual(recorded[0].length, 128 * 1024)
    }

    func testHeaderOnlyTagReaderID3v2AndID3v1TailRead() async throws {
        let id3v2Header = Self.makeSyntheticID3v2Tag(frames: [
            ("TIT2", "Night Drive"),
            ("TPE1", "Synth Artist"),
            ("TRCK", "03/10"),
            ("TDRC", "2023")
        ])

        var id3v1Tail = Data(repeating: 0, count: 128)
        id3v1Tail.replaceSubrange(0..<3, with: Data("TAG".utf8))
        let albumBytes = Data("Neon Album".utf8)
        id3v1Tail.replaceSubrange(63..<(63 + albumBytes.count), with: albumBytes)

        let totalSize: Int64 = 10 * 1024 * 1024
        let provider = MockRangeRemoteProvider(
            files: ["/music/track.mp3": id3v2Header],
            tailSlices: ["/music/track.mp3": (offset: totalSize - 128, data: id3v1Tail)],
            reportedSizes: ["/music/track.mp3": totalSize]
        )

        let reader = HeaderOnlyTagReader(headerReadSize: 128 * 1024)
        let tags = try await reader.readTags(path: "/music/track.mp3", fileSize: totalSize, provider: provider)

        XCTAssertEqual(tags.codec, "MP3")
        XCTAssertEqual(tags.title, "Night Drive")
        XCTAssertEqual(tags.artist, "Synth Artist")
        XCTAssertEqual(tags.album, "Neon Album") // Filled from ID3v1 tail read
        XCTAssertEqual(tags.trackNumber, 3)
        XCTAssertEqual(tags.year, 2023)

        let recorded = await provider.recordedRanges
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded[0].offset, 0)
        XCTAssertEqual(recorded[1].offset, totalSize - 128)
        XCTAssertEqual(recorded[1].length, 128)
    }

    func testHeaderOnlyTagReaderMP4CopyrightAtomTags() {
        let mp4 = Self.makeSyntheticMP4WithITunesTags(
            title: "SEE SEA",
            artist: "HYOLYN",
            albumArtist: "HYOLYN",
            album: "SET UP TIME #3"
        )
        let tags = HeaderOnlyTagReader.parseMP4(headerData: mp4, tailData: nil, fileSize: Int64(mp4.count), fallbackExtension: "m4a")
        XCTAssertEqual(tags.title, "SEE SEA")
        XCTAssertEqual(tags.artist, "HYOLYN")
        XCTAssertEqual(tags.albumArtist, "HYOLYN")
        XCTAssertEqual(tags.album, "SET UP TIME #3")
    }

    func testHeaderOnlyTagReaderID3v22PICUnsyncAndTrailingPadding() {
        // 1. ID3v2.2 with 3-byte frame IDs and PIC front cover
        let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0xFF, 0xD9])
        var v22Body = Data()
        func appendV22Frame(id: String, payload: Data) {
            v22Body.append(Data(id.utf8))
            let len = payload.count
            v22Body.append(contentsOf: [UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            v22Body.append(payload)
        }
        appendV22Frame(id: "TT2", payload: Data([0x00]) + Data("Naked".utf8))
        appendV22Frame(id: "TP1", payload: Data([0x00]) + Data("Namie Amuro".utf8))
        appendV22Frame(id: "TAL", payload: Data([0x00]) + Data("Play".utf8))
        var picPayload = Data([0x00]) // ISO-8859-1
        picPayload.append(Data("JPG".utf8))
        picPayload.append(0x03) // Front cover
        picPayload.append(0x00) // Empty description terminator
        picPayload.append(sampleJPEG)
        appendV22Frame(id: "PIC", payload: picPayload)

        var v22Header = Data("ID3".utf8)
        v22Header.append(contentsOf: [0x02, 0x00, 0x00])
        let v22Size = v22Body.count
        v22Header.append(contentsOf: [
            UInt8((v22Size >> 21) & 0x7F),
            UInt8((v22Size >> 14) & 0x7F),
            UInt8((v22Size >> 7) & 0x7F),
            UInt8(v22Size & 0x7F)
        ])
        v22Header.append(v22Body)

        let v22Tags = HeaderOnlyTagReader.parseID3(headerData: v22Header)
        XCTAssertEqual(v22Tags.title, "Naked")
        XCTAssertEqual(v22Tags.artist, "Namie Amuro")
        XCTAssertEqual(v22Tags.album, "Play")
        XCTAssertEqual(v22Tags.coverArtData, sampleJPEG)
        XCTAssertTrue(ArtworkCache.isCompleteImageData(v22Tags.coverArtData ?? Data()))

        // 2. ID3v2.3 global unsynchronisation (flags = 0x80) wrapping APIC JPEG
        var apicPayload = Data([0x00])
        apicPayload.append(Data("image/jpeg".utf8))
        apicPayload.append(0x00)
        apicPayload.append(0x03) // Front cover
        apicPayload.append(0x00) // Empty description
        apicPayload.append(sampleJPEG)

        var rawV23Body = Data("APIC".utf8)
        rawV23Body.append(contentsOf: Self.uint32BE(UInt32(apicPayload.count)))
        rawV23Body.append(contentsOf: [0x00, 0x00])
        rawV23Body.append(apicPayload)

        // Apply unsynchronisation: insert 0x00 after every 0xFF
        var unsyncedBody = Data()
        for byte in rawV23Body {
            unsyncedBody.append(byte)
            if byte == 0xFF { unsyncedBody.append(0x00) }
        }
        var unsyncHeader = Data("ID3".utf8)
        unsyncHeader.append(contentsOf: [0x03, 0x00, 0x80])
        let uSize = unsyncedBody.count
        unsyncHeader.append(contentsOf: [
            UInt8((uSize >> 21) & 0x7F),
            UInt8((uSize >> 14) & 0x7F),
            UInt8((uSize >> 7) & 0x7F),
            UInt8(uSize & 0x7F)
        ])
        unsyncHeader.append(unsyncedBody)

        let unsyncTags = HeaderOnlyTagReader.parseID3(headerData: unsyncHeader)
        XCTAssertEqual(unsyncTags.coverArtData, sampleJPEG)
        XCTAssertTrue(ArtworkCache.isCompleteImageData(unsyncTags.coverArtData ?? Data()))

        // 3. Trailing null padding > 64 bytes after JPEG EOI must still pass completeness check
        let paddedJPEG = sampleJPEG + Data(repeating: 0x00, count: 256)
        XCTAssertTrue(ArtworkCache.isCompleteImageData(paddedJPEG))
    }

    func testHeaderOnlyTagReaderMP4CovrPrefersFirstCompleteImage() {
        let primaryCover = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0xFF, 0xD9])
        let secondaryPhoto = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0xD9])

        func dataBox(_ img: Data) -> Data {
            var payload = Data([0x00, 0x00, 0x00, 0x0D, 0x00, 0x00, 0x00, 0x00]) // type=JPEG
            payload.append(img)
            return Self.makeMP4Box(typeBytes: Array("data".utf8), payload: payload)
        }

        let covrPayload = dataBox(primaryCover) + dataBox(secondaryPhoto)
        let covrAtom = Self.makeMP4Box(typeBytes: Array("covr".utf8), payload: covrPayload)
        let ilst = Self.makeMP4Box(typeBytes: Array("ilst".utf8), payload: covrAtom)
        let meta = Self.makeMP4Box(typeBytes: Array("meta".utf8), payload: Data([0, 0, 0, 0]) + ilst)
        let udta = Self.makeMP4Box(typeBytes: Array("udta".utf8), payload: meta)
        let moov = Self.makeMP4Box(typeBytes: Array("moov".utf8), payload: udta)

        let tags = HeaderOnlyTagReader.parseMP4(headerData: moov, tailData: nil, fileSize: Int64(moov.count), fallbackExtension: "m4a")
        XCTAssertEqual(tags.coverArtData, primaryCover, "MP4 covr parser must pick the first complete image, not the trailing one")
        XCTAssertEqual(tags.coverArtCandidateSizes, [primaryCover.count, secondaryPhoto.count])
    }

    func testHeaderOnlyTagReaderID3v2UTF16LEPreservesLastCharacter() {
        func utf16LEFrame(id: String, value: String, withNullTerminator: Bool) -> Data {
            var payload = Data([0x01, 0xFF, 0xFE]) // ID3 UTF-16 with LE BOM
            if let encoded = value.data(using: .utf16LittleEndian) {
                payload.append(encoded)
            }
            if withNullTerminator {
                payload.append(contentsOf: [0x00, 0x00])
            }
            var frame = Data(id.utf8)
            frame.append(contentsOf: Self.uint32BE(UInt32(payload.count)))
            frame.append(contentsOf: [0x00, 0x00])
            frame.append(payload)
            return frame
        }

        func buildID3(_ body: Data) -> Data {
            var header = Data("ID3".utf8)
            header.append(contentsOf: [0x03, 0x00, 0x00])
            let size = body.count
            header.append(contentsOf: [
                UInt8((size >> 21) & 0x7F),
                UInt8((size >> 14) & 0x7F),
                UInt8((size >> 7) & 0x7F),
                UInt8(size & 0x7F)
            ])
            header.append(body)
            return header
        }

        // Case 1: UTF-16LE without trailing 0x00 0x00 (last byte is 0x00 high byte of 'n')
        var bodyNoTerm = Data()
        bodyNoTerm.append(utf16LEFrame(id: "TIT2", value: "My Heart Will Go On", withNullTerminator: false))
        bodyNoTerm.append(utf16LEFrame(id: "TPE1", value: "Celine Dion", withNullTerminator: false))
        bodyNoTerm.append(utf16LEFrame(id: "TALB", value: "Diamond Love the Song", withNullTerminator: false))
        let tagsNoTerm = HeaderOnlyTagReader.parseID3(headerData: buildID3(bodyNoTerm))
        XCTAssertEqual(tagsNoTerm.title, "My Heart Will Go On")
        XCTAssertEqual(tagsNoTerm.artist, "Celine Dion")
        XCTAssertEqual(tagsNoTerm.album, "Diamond Love the Song")

        // Case 2: UTF-16LE with trailing 0x00 0x00 null terminator
        var bodyWithTerm = Data()
        bodyWithTerm.append(utf16LEFrame(id: "TIT2", value: "Saving All My Love For You", withNullTerminator: true))
        bodyWithTerm.append(utf16LEFrame(id: "TPE1", value: "Whitney Houston", withNullTerminator: true))
        let tagsWithTerm = HeaderOnlyTagReader.parseID3(headerData: buildID3(bodyWithTerm))
        XCTAssertEqual(tagsWithTerm.title, "Saving All My Love For You")
        XCTAssertEqual(tagsWithTerm.artist, "Whitney Houston")

        // Case 3: UTF-16LE with stray odd trailing 0x00 byte
        var oddFrame = utf16LEFrame(id: "TIT2", value: "How Do I Live", withNullTerminator: false)
        oddFrame.append(0x00)
        let oddSize = UInt32(Int(oddFrame.count) - 10)
        oddFrame.replaceSubrange(4..<8, with: Self.uint32BE(oddSize))
        let tagsOdd = HeaderOnlyTagReader.parseID3(headerData: buildID3(oddFrame))
        XCTAssertEqual(tagsOdd.title, "How Do I Live")
    }

    // MARK: - ArtworkCache Tests

    func testArtworkCacheSidecarNFCNFDMatchingAndPriority() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ArtworkCacheTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = ArtworkCache(cacheDirectory: tempDir)
        let hash = ArtworkCache.albumHash(albumTitle: "Test Album", albumArtist: "Test Artist")

        // Verify sidecar matching priority (cover.jpg > folder.jpg > front.jpg > cover.png)
        let entries = [
            RemoteFileEntry(name: "folder.jpg", path: "/music/folder.jpg", isDirectory: false, size: 16),
            RemoteFileEntry(name: "COVER.JPG", path: "/music/COVER.JPG", isDirectory: false, size: 16)
        ]
        let matched = ArtworkCache.findSidecarArtwork(in: entries)
        XCTAssertEqual(matched?.name, "COVER.JPG")

        // Priority 1: Embedded data caches both 300px and 1000px files
        let embeddedBytes = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let resolution = try await cache.resolveArtwork(
            albumHash: hash,
            albumTitle: "Test Album",
            artistName: "Test Artist",
            embeddedArtData: embeddedBytes,
            directoryEntries: entries,
            provider: nil
        )

        if case let .cached(gridURL, nowPlayingURL, source) = resolution {
            XCTAssertEqual(source, .embedded)
            XCTAssertTrue(gridURL.lastPathComponent.hasSuffix("_300.jpg"))
            XCTAssertTrue(nowPlayingURL.lastPathComponent.hasSuffix("_1000.jpg"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: gridURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: nowPlayingURL.path))
        } else {
            XCTFail("Expected cached artwork resolution")
        }

        // Priority 3: Monogram fallback when no embedded or sidecar artwork exists
        let missingHash = ArtworkCache.albumHash(albumTitle: "Midnight Jazz", albumArtist: "Miles")
        let fallback = try await cache.resolveArtwork(
            albumHash: missingHash,
            albumTitle: "Midnight Jazz",
            artistName: "Miles"
        )
        if case let .monogram(monogram) = fallback {
            XCTAssertEqual(monogram.initials, "MJ")
            XCTAssertTrue(monogram.backgroundColorHex.hasPrefix("#"))
        } else {
            XCTFail("Expected monogram fallback")
        }

        // Truncated JPEG / PNG must be rejected so half-black covers are never cached
        XCTAssertFalse(ArtworkCache.isCompleteImageData(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])))
        XCTAssertTrue(ArtworkCache.isCompleteImageData(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])))
        XCTAssertFalse(ArtworkCache.isCompleteImageData(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])))
        XCTAssertTrue(ArtworkCache.isCompleteImageData(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data("IEND".utf8)))
    }

    // MARK: - Synthetic Fixture Builders

    private static func makeSyntheticFLACHeader(
        sampleRate: Int,
        channels: Int,
        bitDepth: Int,
        totalSamples: UInt64,
        comments: [String],
        pictureData: Data
    ) -> Data {
        var out = Data("fLaC".utf8)

        // Block 0: STREAMINFO (34 bytes)
        var streamInfo = Data(repeating: 0, count: 34)
        let sr = UInt64(sampleRate)
        let ch = UInt64(channels - 1)
        let bps = UInt64(bitDepth - 1)
        streamInfo[10] = UInt8((sr >> 12) & 0xFF)
        streamInfo[11] = UInt8((sr >> 4) & 0xFF)
        streamInfo[12] = UInt8(((sr & 0x0F) << 4) | ((ch & 0x07) << 1) | ((bps >> 4) & 0x01))
        streamInfo[13] = UInt8(((bps & 0x0F) << 4) | ((totalSamples >> 32) & 0x0F))
        streamInfo[14] = UInt8((totalSamples >> 24) & 0xFF)
        streamInfo[15] = UInt8((totalSamples >> 16) & 0xFF)
        streamInfo[16] = UInt8((totalSamples >> 8) & 0xFF)
        streamInfo[17] = UInt8(totalSamples & 0xFF)
        out.append(contentsOf: flacBlockHeader(isLast: false, type: 0, length: streamInfo.count))
        out.append(streamInfo)

        // Block 4: VORBIS_COMMENT
        var vc = Data()
        let vendor = Data("SymfoniumTest".utf8)
        vc.append(contentsOf: uint32LE(UInt32(vendor.count)))
        vc.append(vendor)
        vc.append(contentsOf: uint32LE(UInt32(comments.count)))
        for comment in comments {
            let bytes = Data(comment.utf8)
            vc.append(contentsOf: uint32LE(UInt32(bytes.count)))
            vc.append(bytes)
        }
        out.append(contentsOf: flacBlockHeader(isLast: false, type: 4, length: vc.count))
        out.append(vc)

        // Block 6: PICTURE (last block)
        var pic = Data()
        pic.append(contentsOf: uint32BE(3)) // Front cover
        let mime = Data("image/jpeg".utf8)
        pic.append(contentsOf: uint32BE(UInt32(mime.count)))
        pic.append(mime)
        pic.append(contentsOf: uint32BE(0)) // Description length
        pic.append(contentsOf: [UInt8](repeating: 0, count: 16)) // width, height, depth, colors
        pic.append(contentsOf: uint32BE(UInt32(pictureData.count)))
        pic.append(pictureData)
        out.append(contentsOf: flacBlockHeader(isLast: true, type: 6, length: pic.count))
        out.append(pic)

        return out
    }

    private static func makeSyntheticID3v2Tag(frames: [(String, String)]) -> Data {
        var body = Data()
        for (id, value) in frames {
            var payload = Data([0x03]) // UTF-8
            payload.append(Data(value.utf8))
            body.append(Data(id.utf8))
            body.append(contentsOf: uint32BE(UInt32(payload.count)))
            body.append(contentsOf: [0x00, 0x00]) // flags
            body.append(payload)
        }

        var header = Data("ID3".utf8)
        header.append(contentsOf: [0x03, 0x00, 0x00]) // ID3v2.3
        let size = body.count
        header.append(contentsOf: [
            UInt8((size >> 21) & 0x7F),
            UInt8((size >> 14) & 0x7F),
            UInt8((size >> 7) & 0x7F),
            UInt8(size & 0x7F)
        ])
        header.append(body)
        return header
    }

    private static func flacBlockHeader(isLast: Bool, type: UInt8, length: Int) -> [UInt8] {
        [
            (isLast ? 0x80 : 0x00) | (type & 0x7F),
            UInt8((length >> 16) & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8(length & 0xFF)
        ]
    }

    private static func uint32LE(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF)
        ]
    }

    private static func uint32BE(_ value: UInt32) -> [UInt8] {
        [
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        ]
    }

    private static func makeMP4Box(typeBytes: [UInt8], payload: Data) -> Data {
        var box = Data()
        box.append(contentsOf: uint32BE(UInt32(8 + payload.count)))
        box.append(contentsOf: typeBytes)
        box.append(payload)
        return box
    }

    private static func makeSyntheticMP4WithITunesTags(
        title: String,
        artist: String,
        albumArtist: String,
        album: String
    ) -> Data {
        func textItem(typeBytes: [UInt8], value: String) -> Data {
            var dataPayload = Data([0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]) // type=UTF-8
            dataPayload.append(Data(value.utf8))
            let dataAtom = makeMP4Box(typeBytes: Array("data".utf8), payload: dataPayload)
            return makeMP4Box(typeBytes: typeBytes, payload: dataAtom)
        }

        var ilstPayload = Data()
        // ©nam, ©ART, aART, ©alb (0xA9 is the ISO-8859-1 copyright byte used by iTunes/MP4)
        ilstPayload.append(textItem(typeBytes: [0xA9, 0x6E, 0x61, 0x6D], value: title))
        ilstPayload.append(textItem(typeBytes: [0xA9, 0x41, 0x52, 0x54], value: artist))
        ilstPayload.append(textItem(typeBytes: Array("aART".utf8), value: albumArtist))
        ilstPayload.append(textItem(typeBytes: [0xA9, 0x61, 0x6C, 0x62], value: album))

        let ilst = makeMP4Box(typeBytes: Array("ilst".utf8), payload: ilstPayload)
        var metaPayload = Data([0x00, 0x00, 0x00, 0x00]) // version/flags
        metaPayload.append(ilst)
        let meta = makeMP4Box(typeBytes: Array("meta".utf8), payload: metaPayload)
        let udta = makeMP4Box(typeBytes: Array("udta".utf8), payload: meta)
        let moov = makeMP4Box(typeBytes: Array("moov".utf8), payload: udta)
        let ftyp = makeMP4Box(typeBytes: Array("ftyp".utf8), payload: Data("M4A \0\0\0\0isom".utf8))
        return ftyp + moov
    }
}

// MARK: - Mock RemoteMediaProvider

private actor MockRangeRemoteProvider: RemoteMediaProvider {
    struct RangeRequest: Equatable, Sendable {
        let path: String
        let offset: Int64
        let length: Int
    }

    nonisolated let profile: ServerProfile
    private let files: [String: Data]
    private let tailSlices: [String: (offset: Int64, data: Data)]
    private let reportedSizes: [String: Int64]
    private(set) var recordedRanges: [RangeRequest] = []

    init(
        files: [String: Data],
        tailSlices: [String: (offset: Int64, data: Data)] = [:],
        reportedSizes: [String: Int64] = [:]
    ) {
        self.profile = ServerProfile(name: "MockNAS", protocolType: .webdav, primaryHost: "192.168.1.50")
        self.files = files
        self.tailSlices = tailSlices
        self.reportedSizes = reportedSizes
    }

    func testConnection() async throws -> ServerCapabilities {
        ServerCapabilities(supportsRangeRequests: true)
    }

    func listDirectory(path: String) async throws -> [RemoteFileEntry] {
        []
    }

    func stat(path: String) async throws -> RemoteFileEntry {
        let normalized = RemotePathUtilities.normalizePath(path)
        let size = reportedSizes[normalized] ?? Int64(files[normalized]?.count ?? 0)
        return RemoteFileEntry(
            name: (normalized as NSString).lastPathComponent,
            path: normalized,
            isDirectory: false,
            size: size
        )
    }

    func readRange(path: String, offset: Int64, length: Int) async throws -> Data {
        let normalized = RemotePathUtilities.normalizePath(path)
        recordedRanges.append(RangeRequest(path: normalized, offset: offset, length: length))

        if let tail = tailSlices[normalized], offset >= tail.offset {
            let localStart = Int(offset - tail.offset)
            let localEnd = min(tail.data.count, localStart + length)
            guard localStart < tail.data.count else { return Data() }
            return Data(tail.data[localStart..<localEnd])
        }

        guard let data = files[normalized] else {
            throw RemoteProviderError.notFound(path: normalized)
        }
        let start = Int(min(Int64(data.count), max(0, offset)))
        let end = min(data.count, start + max(0, length))
        return Data(data[start..<end])
    }

    func openReadStream(path: String, offset: Int64) async throws -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}

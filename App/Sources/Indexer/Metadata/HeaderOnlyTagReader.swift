import Core
import Foundation
@_exported import RemoteProviders

/// Extracted audio metadata and embedded media locations from a remote or local audio file's headers.
public struct AudioTagMetadata: Sendable, Equatable {
    public var title: String?
    public var artist: String?
    public var albumArtist: String?
    public var album: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var genre: String?
    public var duration: TimeInterval?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var bitrate: Int?
    public var channels: Int?
    public var codec: String
    public var replayGainTrackDB: Double?
    public var replayGainAlbumDB: Double?
    public var embeddedLyrics: String?
    public var coverArtRange: Range<Int64>?
    public var coverArtData: Data?
    public var coverArtMimeType: String?
    public var coverArtCandidateSizes: [Int]

    public init(
        title: String? = nil,
        artist: String? = nil,
        albumArtist: String? = nil,
        album: String? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        year: Int? = nil,
        genre: String? = nil,
        duration: TimeInterval? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        bitrate: Int? = nil,
        channels: Int? = nil,
        codec: String = "UNKNOWN",
        replayGainTrackDB: Double? = nil,
        replayGainAlbumDB: Double? = nil,
        embeddedLyrics: String? = nil,
        coverArtRange: Range<Int64>? = nil,
        coverArtData: Data? = nil,
        coverArtMimeType: String? = nil,
        coverArtCandidateSizes: [Int] = []
    ) {
        self.title = title
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.year = year
        self.genre = genre
        self.duration = duration
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.bitrate = bitrate
        self.channels = channels
        self.codec = codec
        self.replayGainTrackDB = replayGainTrackDB
        self.replayGainAlbumDB = replayGainAlbumDB
        self.embeddedLyrics = embeddedLyrics
        self.coverArtRange = coverArtRange
        self.coverArtData = coverArtData
        self.coverArtMimeType = coverArtMimeType
        self.coverArtCandidateSizes = coverArtCandidateSizes
    }
}

/// Reads audio metadata using strictly bounded byte-range requests (`RemoteMediaProvider.readRange`)
/// so large lossless files are never downloaded in full during library indexing.
public struct HeaderOnlyTagReader: Sendable {
    /// Default initial header read size (128 KB).
    public static let defaultHeaderReadSize: Int = 128 * 1024
    /// Default tail read size for EOF `moov` atoms (128 KB).
    public static let defaultTailReadSize: Int = 128 * 1024

    public let headerReadSize: Int
    public let tailReadSize: Int

    public init(
        headerReadSize: Int = HeaderOnlyTagReader.defaultHeaderReadSize,
        tailReadSize: Int = HeaderOnlyTagReader.defaultTailReadSize
    ) {
        self.headerReadSize = max(4096, headerReadSize)
        self.tailReadSize = max(128, tailReadSize)
    }

    /// Reads only header (and if needed, tail) byte ranges from `provider` to extract audio tags.
    public func readTags(
        path: String,
        fileSize: Int64? = nil,
        provider: any RemoteMediaProvider
    ) async throws -> AudioTagMetadata {
        let resolvedSize: Int64?
        if let fileSize, fileSize > 0 {
            resolvedSize = fileSize
        } else {
            resolvedSize = try? await provider.stat(path: path).size
        }

        let initialLength: Int
        if let resolvedSize, resolvedSize > 0 {
            initialLength = Int(min(Int64(headerReadSize), resolvedSize))
        } else {
            initialLength = headerReadSize
        }

        let headerData = try await provider.readRange(path: path, offset: 0, length: initialLength)
        let ext = (path as NSString).pathExtension.lowercased()

        // Detect container by magic bytes first, falling back to file extension.
        if headerData.starts(with: [0x66, 0x4C, 0x61, 0x43]) || ext == "flac" { // "fLaC"
            var metadata = Self.parseFLAC(headerData: headerData, fileSize: resolvedSize)
            if metadata.codec == "UNKNOWN" { metadata.codec = "FLAC" }
            return metadata
        }

        if Self.looksLikeWAV(headerData) || ext == "wav" || ext == "wave" {
            var metadata = Self.parseWAV(headerData: headerData, fileSize: resolvedSize)
            if metadata.codec == "UNKNOWN" { metadata.codec = "WAV" }
            return metadata
        }

        if headerData.starts(with: [0x4D, 0x41, 0x43, 0x20]) || ext == "ape" { // "MAC "
            var metadata = Self.parseAPE(headerData: headerData, fileSize: resolvedSize)
            if metadata.codec == "UNKNOWN" { metadata.codec = "APE" }
            return metadata
        }

        if Self.looksLikeMP4(headerData) || ext == "m4a" || ext == "mp4" || ext == "alac" || ext == "aac" {
            // If `moov` starts in header but exceeds initial 128 KB (common when `covr` art is embedded),
            // fetch the full `moov` atom (up to 4 MB) so tags AND cover art are never truncated.
            if let moovSpan = Self.locateAtomSpan(named: "moov", in: headerData) {
                if moovSpan.fullEnd <= Int64(headerData.count) {
                    return Self.parseMP4(headerData: headerData, tailData: nil, fileSize: resolvedSize, fallbackExtension: ext)
                }
                let maxMoovBytes: Int64 = 4 * 1024 * 1024
                let moovLen = moovSpan.fullEnd - moovSpan.start
                if moovLen > 0 && moovLen <= maxMoovBytes,
                   let fullMoov = try? await provider.readRange(path: path, offset: moovSpan.start, length: Int(moovLen)) {
                    var meta = AudioTagMetadata(codec: ext.isEmpty || ext == "m4a" ? "AAC" : ext.uppercased())
                    Self.parseMoovAtom(fullMoov[fullMoov.startIndex..<fullMoov.endIndex], into: &meta)
                    if meta.bitrate == nil, let resolvedSize, resolvedSize > 0, let duration = meta.duration, duration > 0 {
                        meta.bitrate = Int((Double(resolvedSize) * 8.0 / duration) / 1000.0)
                    }
                    return meta
                }
                // Fallback: parse metadata safely without emitting truncated cover art.
                return Self.parseMP4(headerData: headerData, tailData: nil, fileSize: resolvedSize, fallbackExtension: ext)
            }

            // Otherwise `moov` likely resides at EOF after `mdat`.
            var tailData: Data?
            if let resolvedSize, resolvedSize > Int64(headerData.count) {
                let tailLength = Int(min(Int64(tailReadSize), resolvedSize - Int64(headerData.count)))
                let tailOffset = resolvedSize - Int64(tailLength)
                if let fetchedTail = try? await provider.readRange(path: path, offset: tailOffset, length: tailLength) {
                    tailData = fetchedTail
                    if let moovIdx = Self.findMoovSignature(in: fetchedTail) {
                        let moovStartInTail = moovIdx - 4
                        let moovSize = Int64(Self.readUInt32BE(fetchedTail, at: moovStartInTail))
                        if moovSize > Int64(fetchedTail.count - moovStartInTail) && moovSize <= 4 * 1024 * 1024 {
                            // Tail read cut off the beginning/end of `moov`; re-read the exact full `moov` atom.
                            let exactOffset = tailOffset + Int64(moovStartInTail)
                            if exactOffset >= 0,
                               let fullMoov = try? await provider.readRange(path: path, offset: exactOffset, length: Int(moovSize)) {
                                var meta = AudioTagMetadata(codec: ext.isEmpty || ext == "m4a" ? "AAC" : ext.uppercased())
                                Self.parseMoovAtom(fullMoov[fullMoov.startIndex..<fullMoov.endIndex], into: &meta)
                                if meta.bitrate == nil, resolvedSize > 0, let duration = meta.duration, duration > 0 {
                                    meta.bitrate = Int((Double(resolvedSize) * 8.0 / duration) / 1000.0)
                                }
                                return meta
                            }
                        }
                    }
                }
            }
            return Self.parseMP4(headerData: headerData, tailData: tailData, fileSize: resolvedSize, fallbackExtension: ext)
        }

        // Default to ID3v2 / MPEG (MP3, etc.) with optional 128-byte ID3v1 tail read.
        // Only expand when the initial 128 KB header read actually filled up AND the ID3v2 tag
        // extends past it (common with embedded APIC/PIC covers > 128 KB).
        var mp3Header = headerData
        if mp3Header.count >= 10,
           mp3Header.count >= initialLength,
           mp3Header[0] == 0x49, mp3Header[1] == 0x44, mp3Header[2] == 0x33 {
            let tagTotalEnd = 10 + Self.readSyncSafeInt(mp3Header, at: 6)
            if tagTotalEnd > mp3Header.count {
                let desiredLength = min(tagTotalEnd + 8192, 6 * 1024 * 1024)
                let cappedLength: Int
                if let resolvedSize, resolvedSize > 0 {
                    cappedLength = Int(min(Int64(desiredLength), resolvedSize))
                } else {
                    cappedLength = desiredLength
                }
                if cappedLength > mp3Header.count,
                   let expanded = try? await provider.readRange(path: path, offset: 0, length: cappedLength) {
                    mp3Header = expanded
                }
            }
        }

        var tailData: Data?
        if let resolvedSize, resolvedSize >= 128, resolvedSize > Int64(mp3Header.count) {
            tailData = try? await provider.readRange(path: path, offset: resolvedSize - 128, length: 128)
        } else if let resolvedSize, resolvedSize >= 128, mp3Header.count >= Int(resolvedSize) {
            tailData = mp3Header.suffix(128)
        }

        var metadata = Self.parseID3(headerData: mp3Header, tailData: tailData, fileSize: resolvedSize)
        if metadata.codec == "UNKNOWN", !ext.isEmpty {
            metadata.codec = ext.uppercased()
        }
        return metadata
    }

    // MARK: - WAV Parser

    private static func looksLikeWAV(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        return data[0] == 0x52 && data[1] == 0x49 && data[2] == 0x46 && data[3] == 0x46 // "RIFF"
            && data[8] == 0x57 && data[9] == 0x41 && data[10] == 0x56 && data[11] == 0x45 // "WAVE"
    }

    /// Parses RIFF/WAVE `fmt ` and `data` chunk headers for sample rate, bit depth, channels, and duration.
    public static func parseWAV(headerData: Data, fileSize: Int64? = nil) -> AudioTagMetadata {
        var meta = AudioTagMetadata(codec: "WAV")
        guard looksLikeWAV(headerData) else { return meta }

        var offset = 12
        var byteRate: UInt32 = 0
        var dataSize: Int64?

        while offset + 8 <= headerData.count {
            let chunkID = String(bytes: headerData[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int64(readUInt32LE(headerData, at: offset + 4))
            let payloadStart = offset + 8

            if chunkID == "fmt ", payloadStart + 16 <= headerData.count {
                let channels = Int(readUInt16LE(headerData, at: payloadStart + 2))
                let sampleRate = Int(readUInt32LE(headerData, at: payloadStart + 4))
                byteRate = readUInt32LE(headerData, at: payloadStart + 8)
                let bitDepth = Int(readUInt16LE(headerData, at: payloadStart + 14))
                if channels > 0 { meta.channels = channels }
                if sampleRate > 0 { meta.sampleRate = sampleRate }
                if bitDepth > 0 { meta.bitDepth = bitDepth }
            } else if chunkID == "data" {
                if chunkSize > 0 {
                    dataSize = chunkSize
                }
                break
            }

            let paddedSize = chunkSize + (chunkSize % 2)
            guard paddedSize >= 0, Int64(payloadStart) + paddedSize <= Int64(Int.max) else { break }
            offset = payloadStart + Int(paddedSize)
        }

        if byteRate > 0 {
            meta.bitrate = Int((Double(byteRate) * 8.0) / 1000.0)
            let effectiveBytes = dataSize ?? fileSize.map { max(0, $0 - 44) }
            if let effectiveBytes, effectiveBytes > 0 {
                meta.duration = Double(effectiveBytes) / Double(byteRate)
            }
        }
        return meta
    }

    // MARK: - Monkey's Audio (APE) Parser

    /// Parses Monkey's Audio (`"MAC "`) container headers (both v3.98+ descriptor/header and legacy pre-3.98).
    public static func parseAPE(headerData: Data, fileSize: Int64? = nil) -> AudioTagMetadata {
        var meta = AudioTagMetadata(codec: "APE")
        guard headerData.count >= 32,
              headerData[0] == 0x4D, headerData[1] == 0x41, headerData[2] == 0x43, headerData[3] == 0x20 else {
            return meta
        }

        let version = Int(readUInt16LE(headerData, at: 4))
        var totalFrames: UInt32 = 0
        var blocksPerFrame: UInt32 = 0
        var finalFrameBlocks: UInt32 = 0

        if version >= 3980 {
            // APE_DESCRIPTOR (52 bytes) followed by APE_HEADER (24 bytes)
            guard headerData.count >= 52 else { return meta }
            let descriptorBytes = Int(readUInt32LE(headerData, at: 8))
            let headerStart = max(52, descriptorBytes)
            guard headerStart + 24 <= headerData.count else { return meta }

            blocksPerFrame = readUInt32LE(headerData, at: headerStart + 4)
            finalFrameBlocks = readUInt32LE(headerData, at: headerStart + 8)
            totalFrames = readUInt32LE(headerData, at: headerStart + 12)
            let bitDepth = Int(readUInt16LE(headerData, at: headerStart + 16))
            let channels = Int(readUInt16LE(headerData, at: headerStart + 18))
            let sampleRate = Int(readUInt32LE(headerData, at: headerStart + 20))

            if bitDepth > 0 { meta.bitDepth = bitDepth }
            if channels > 0 { meta.channels = channels }
            if sampleRate > 0 { meta.sampleRate = sampleRate }
        } else {
            // Legacy APE header (< 3.98)
            let channels = Int(readUInt16LE(headerData, at: 10))
            let sampleRate = Int(readUInt32LE(headerData, at: 12))
            totalFrames = readUInt32LE(headerData, at: 24)
            finalFrameBlocks = readUInt32LE(headerData, at: 28)
            let compLevel = Int(readUInt16LE(headerData, at: 6))
            let flags = Int(readUInt16LE(headerData, at: 8))
            blocksPerFrame = (version >= 3950 || (version >= 3900 && compLevel >= 4000)) ? 294_912 : 73_728
            if (flags & 0x0001) != 0 {
                meta.bitDepth = 8
            } else if (flags & 0x0008) != 0 {
                meta.bitDepth = 24
            } else {
                meta.bitDepth = 16
            }
            if channels > 0 { meta.channels = channels }
            if sampleRate > 0 { meta.sampleRate = sampleRate }
        }

        if let sampleRate = meta.sampleRate, sampleRate > 0, totalFrames > 0 {
            let totalBlocks = UInt64(totalFrames - 1) * UInt64(blocksPerFrame) + UInt64(finalFrameBlocks)
            let duration = Double(totalBlocks) / Double(sampleRate)
            if duration > 0 {
                meta.duration = duration
                if let fileSize, fileSize > 0 {
                    meta.bitrate = Int((Double(fileSize) * 8.0 / duration) / 1000.0)
                }
            }
        }
        return meta
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    // MARK: - FLAC Parser

    /// Parses FLAC `STREAMINFO`, `VORBIS_COMMENT`, and `PICTURE` metadata blocks from header bytes.
    public static func parseFLAC(headerData: Data, fileSize: Int64? = nil) -> AudioTagMetadata {
        var meta = AudioTagMetadata(codec: "FLAC")
        guard headerData.count >= 4,
              headerData[0] == 0x66, headerData[1] == 0x4C, headerData[2] == 0x61, headerData[3] == 0x43
        else {
            return meta
        }

        var cursor = 4
        while cursor + 4 <= headerData.count {
            let blockHeader = headerData[cursor]
            let isLast = (blockHeader & 0x80) != 0
            let blockType = blockHeader & 0x7F
            let blockLength = (Int(headerData[cursor + 1]) << 16)
                | (Int(headerData[cursor + 2]) << 8)
                | Int(headerData[cursor + 3])
            let payloadStart = cursor + 4
            let payloadEnd = payloadStart + blockLength

            guard payloadEnd <= headerData.count else {
                // If a PICTURE block exceeds the initial 128 KB window, still record its byte range.
                if blockType == 6, payloadStart + 32 <= headerData.count {
                    parseFLACPictureHeaderOnly(
                        headerData: headerData,
                        payloadStart: payloadStart,
                        payloadEnd: payloadEnd,
                        into: &meta
                    )
                }
                break
            }

            let payload = headerData[payloadStart..<payloadEnd]
            switch blockType {
            case 0: // STREAMINFO
                parseFLACStreamInfo(payload, fileSize: fileSize, into: &meta)
            case 4: // VORBIS_COMMENT
                parseVorbisComments(payload, into: &meta)
            case 6: // PICTURE
                parseFLACPicture(
                    headerData: headerData,
                    payloadStart: payloadStart,
                    payloadEnd: payloadEnd,
                    into: &meta
                )
            default:
                break
            }

            cursor = payloadEnd
            if isLast { break }
        }

        return meta
    }

    private static func parseFLACStreamInfo(_ payload: Data.SubSequence, fileSize: Int64?, into meta: inout AudioTagMetadata) {
        guard payload.count >= 18 else { return }
        let base = payload.startIndex
        // Bytes 10..17 contain sample rate (20 bits), channels-1 (3 bits), bps-1 (5 bits), total samples (36 bits).
        let b10 = UInt64(payload[base + 10])
        let b11 = UInt64(payload[base + 11])
        let b12 = UInt64(payload[base + 12])
        let b13 = UInt64(payload[base + 13])
        let b14 = UInt64(payload[base + 14])
        let b15 = UInt64(payload[base + 15])
        let b16 = UInt64(payload[base + 16])
        let b17 = UInt64(payload[base + 17])

        let sampleRate = Int((b10 << 12) | (b11 << 4) | (b12 >> 4))
        let channels = Int(((b12 >> 1) & 0x07) + 1)
        let bitDepth = Int((((b12 & 0x01) << 4) | (b13 >> 4)) + 1)
        let totalSamples = ((b13 & 0x0F) << 32) | (b14 << 24) | (b15 << 16) | (b16 << 8) | b17

        if sampleRate > 0 {
            meta.sampleRate = sampleRate
            if totalSamples > 0 {
                let duration = Double(totalSamples) / Double(sampleRate)
                meta.duration = duration
                if let fileSize, fileSize > 0, duration > 0 {
                    meta.bitrate = Int((Double(fileSize) * 8.0 / duration) / 1000.0)
                }
            }
        }
        meta.channels = channels
        meta.bitDepth = bitDepth
    }

    private static func parseVorbisComments(_ payload: Data.SubSequence, into meta: inout AudioTagMetadata) {
        var idx = payload.startIndex
        guard idx + 4 <= payload.endIndex else { return }
        let vendorLen = Int(readUInt32LE(payload, at: idx))
        idx += 4 + vendorLen
        guard idx + 4 <= payload.endIndex else { return }
        let commentCount = Int(readUInt32LE(payload, at: idx))
        idx += 4

        for _ in 0..<commentCount {
            guard idx + 4 <= payload.endIndex else { break }
            let len = Int(readUInt32LE(payload, at: idx))
            idx += 4
            guard len >= 0, idx + len <= payload.endIndex else { break }
            if let entry = String(data: Data(payload[idx..<(idx + len)]), encoding: .utf8),
               let eqIndex = entry.firstIndex(of: "=") {
                let key = entry[..<eqIndex].uppercased()
                let value = String(entry[entry.index(after: eqIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                applyTag(key: key, value: value, into: &meta)
            }
            idx += len
        }
    }

    private static func parseFLACPicture(
        headerData: Data,
        payloadStart: Int,
        payloadEnd: Int,
        into meta: inout AudioTagMetadata
    ) {
        guard let info = extractFLACPictureLayout(headerData: headerData, payloadStart: payloadStart, payloadEnd: payloadEnd) else {
            return
        }
        if meta.coverArtRange == nil {
            meta.coverArtRange = Int64(info.imageStart)..<Int64(info.imageEnd)
            meta.coverArtMimeType = info.mimeType
            if info.imageEnd <= headerData.count {
                meta.coverArtData = Data(headerData[info.imageStart..<info.imageEnd])
            }
        }
    }

    private static func parseFLACPictureHeaderOnly(
        headerData: Data,
        payloadStart: Int,
        payloadEnd: Int,
        into meta: inout AudioTagMetadata
    ) {
        guard let info = extractFLACPictureLayout(headerData: headerData, payloadStart: payloadStart, payloadEnd: payloadEnd) else {
            return
        }
        if meta.coverArtRange == nil {
            meta.coverArtRange = Int64(info.imageStart)..<Int64(info.imageEnd)
            meta.coverArtMimeType = info.mimeType
        }
    }

    private static func extractFLACPictureLayout(
        headerData: Data,
        payloadStart: Int,
        payloadEnd: Int
    ) -> (mimeType: String, imageStart: Int, imageEnd: Int)? {
        var idx = payloadStart
        guard idx + 8 <= headerData.count else { return nil }
        idx += 4 // pictureType
        let mimeLen = Int(readUInt32BE(headerData, at: idx))
        idx += 4
        guard mimeLen >= 0, idx + mimeLen + 4 <= headerData.count else { return nil }
        let mimeType = String(data: Data(headerData[idx..<(idx + mimeLen)]), encoding: .ascii) ?? "image/jpeg"
        idx += mimeLen

        let descLen = Int(readUInt32BE(headerData, at: idx))
        idx += 4
        guard descLen >= 0, idx + descLen + 20 <= headerData.count else { return nil }
        idx += descLen
        idx += 16 // width, height, depth, colorCount

        let dataLen = Int(readUInt32BE(headerData, at: idx))
        idx += 4
        let imageStart = idx
        let imageEnd = min(payloadEnd, imageStart + max(0, dataLen))
        guard imageStart <= imageEnd else { return nil }
        return (mimeType, imageStart, imageEnd)
    }

    // MARK: - ID3v2 + ID3v1 Parser

    /// Parses ID3v2.2/v2.3/v2.4 frames (including unsynchronisation and `PIC`/`APIC`),
    /// MPEG audio frame header, and optional 128-byte ID3v1 tail.
    public static func parseID3(
        headerData: Data,
        tailData: Data? = nil,
        fileSize: Int64? = nil
    ) -> AudioTagMetadata {
        var meta = AudioTagMetadata(codec: "MP3")
        var audioStartOffset = 0
        var hasFrontCover = false

        if headerData.count >= 10,
           headerData[0] == 0x49, headerData[1] == 0x44, headerData[2] == 0x33 { // "ID3"
            let majorVersion = headerData[3]
            let flags = headerData[5]
            let globalUnsync = (flags & 0x80) != 0
            let tagSize = readSyncSafeInt(headerData, at: 6)
            let rawTagEnd = min(headerData.count, 10 + tagSize)
            audioStartOffset = 10 + tagSize

            // In ID3v2.2 and ID3v2.3, unsynchronisation applies across the whole tag body.
            let bodyData: Data
            let bodyBaseOffset: Int
            if globalUnsync && majorVersion <= 3 {
                bodyData = removeID3Unsynchronisation(headerData[10..<rawTagEnd])
                bodyBaseOffset = 10
            } else {
                bodyData = Data(headerData[10..<rawTagEnd])
                bodyBaseOffset = 10
            }

            let tagEnd = bodyData.count
            var cursor = 0
            if majorVersion >= 3, (flags & 0x40) != 0, cursor + 4 <= tagEnd {
                let extSize = majorVersion == 4
                    ? readSyncSafeInt(bodyData, at: cursor)
                    : Int(readUInt32BE(bodyData, at: cursor))
                cursor += max(4, extSize)
            }

            if majorVersion == 2 {
                // ID3v2.2: 3-byte frame ID + 3-byte big-endian size (6-byte header).
                while cursor + 6 <= tagEnd {
                    let frameIDBytes = bodyData[cursor..<(cursor + 3)]
                    if frameIDBytes.allSatisfy({ $0 == 0 }) { break }
                    guard let frameID = String(data: Data(frameIDBytes), encoding: .ascii) else { break }

                    let frameSize = (Int(bodyData[cursor + 3]) << 16)
                        | (Int(bodyData[cursor + 4]) << 8)
                        | Int(bodyData[cursor + 5])
                    let payloadStart = cursor + 6
                    let payloadEnd = payloadStart + frameSize
                    guard frameSize > 0, payloadEnd <= tagEnd else { break }

                    let payload = bodyData[payloadStart..<payloadEnd]
                    parseID3v22Frame(
                        id: frameID,
                        payload: payload,
                        payloadOffset: bodyBaseOffset + payloadStart,
                        hasFrontCover: &hasFrontCover,
                        into: &meta
                    )
                    cursor = payloadEnd
                }
            } else {
                // ID3v2.3 / ID3v2.4: 4-byte frame ID + 4-byte size + 2-byte flags (10-byte header).
                while cursor + 10 <= tagEnd {
                    let frameIDBytes = bodyData[cursor..<(cursor + 4)]
                    if frameIDBytes.allSatisfy({ $0 == 0 }) { break }
                    guard let frameID = String(data: Data(frameIDBytes), encoding: .ascii) else { break }

                    let rawSizeBE = Int(readUInt32BE(bodyData, at: cursor + 4))
                    let rawSizeSync = readSyncSafeInt(bodyData, at: cursor + 4)
                    var frameSize: Int
                    if majorVersion == 4 {
                        // Some taggers write big-endian UInt32 sizes in v2.4 instead of sync-safe ints.
                        let hasHighBit = (bodyData[cursor + 4] | bodyData[cursor + 5] | bodyData[cursor + 6] | bodyData[cursor + 7]) & 0x80 != 0
                        if hasHighBit && rawSizeBE > 0 && (cursor + 10 + rawSizeBE <= tagEnd) {
                            frameSize = rawSizeBE
                        } else if cursor + 10 + rawSizeSync <= tagEnd {
                            frameSize = rawSizeSync
                            // Verify next frame ID if the sync-safe value disagrees with BE and leaves room.
                            let syncNext = cursor + 10 + rawSizeSync
                            let beNext = cursor + 10 + rawSizeBE
                            if rawSizeBE != rawSizeSync,
                               beNext <= tagEnd,
                               syncNext + 4 <= tagEnd,
                               !looksLikeValidID3FrameIDOrPadding(bodyData, at: syncNext),
                               (beNext == tagEnd || looksLikeValidID3FrameIDOrPadding(bodyData, at: beNext)) {
                                frameSize = rawSizeBE
                            }
                        } else if rawSizeBE > 0 && (cursor + 10 + rawSizeBE <= tagEnd) {
                            frameSize = rawSizeBE
                        } else {
                            break
                        }
                    } else {
                        frameSize = rawSizeBE
                    }

                    let frameFlags2 = bodyData[cursor + 9]
                    var payloadStart = cursor + 10
                    let payloadEnd = payloadStart + frameSize
                    guard frameSize > 0, payloadEnd <= tagEnd else { break }

                    var frameSlice = bodyData[payloadStart..<payloadEnd]
                    if majorVersion == 4 {
                        // Data length indicator flag (bit 0) prepends a 4-byte sync-safe length.
                        if (frameFlags2 & 0x01) != 0, frameSlice.count >= 4 {
                            frameSlice = frameSlice.dropFirst(4)
                            payloadStart += 4
                        }
                        // Unsynchronisation flag (global or per-frame bit 1).
                        if globalUnsync || (frameFlags2 & 0x02) != 0 {
                            let deunsynced = removeID3Unsynchronisation(frameSlice)
                            frameSlice = deunsynced[deunsynced.startIndex..<deunsynced.endIndex]
                        }
                    }

                    parseID3Frame(
                        id: frameID,
                        payload: frameSlice,
                        payloadOffset: bodyBaseOffset + payloadStart,
                        hasFrontCover: &hasFrontCover,
                        into: &meta
                    )
                    cursor = payloadEnd
                }
            }
        }

        // Parse MPEG frame header for sampleRate / bitrate / channels / duration.
        if audioStartOffset < headerData.count {
            parseMPEGFrameInfo(headerData: headerData, searchStart: audioStartOffset, fileSize: fileSize, into: &meta)
        }

        // Fallback to ID3v1 tail if available.
        if let tailData, tailData.count >= 128 {
            let v1 = tailData.suffix(128)
            parseID3v1(v1, into: &meta)
        }

        return meta
    }

    private static func looksLikeValidID3FrameIDOrPadding(_ data: Data, at offset: Int) -> Bool {
        guard offset + 4 <= data.count else { return false }
        let slice = data[offset..<(offset + 4)]
        if slice.allSatisfy({ $0 == 0 }) { return true }
        return slice.allSatisfy { ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) }
    }

    private static func removeID3Unsynchronisation(_ input: Data.SubSequence) -> Data {
        var out = Data()
        out.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            let byte = input[i]
            out.append(byte)
            if byte == 0xFF {
                let next = input.index(after: i)
                if next < input.endIndex && input[next] == 0x00 {
                    i = input.index(after: next)
                    continue
                }
            }
            i = input.index(after: i)
        }
        return out
    }

    private static func parseID3v22Frame(
        id: String,
        payload: Data.SubSequence,
        payloadOffset: Int,
        hasFrontCover: inout Bool,
        into meta: inout AudioTagMetadata
    ) {
        switch id {
        case "TT2":
            meta.title = meta.title ?? decodeID3Text(payload)
        case "TP1":
            meta.artist = meta.artist ?? decodeID3Text(payload)
        case "TP2":
            meta.albumArtist = meta.albumArtist ?? decodeID3Text(payload)
        case "TAL":
            meta.album = meta.album ?? decodeID3Text(payload)
        case "TRK":
            if let text = decodeID3Text(payload) {
                meta.trackNumber = meta.trackNumber ?? parseLeadingInt(text)
            }
        case "TPA":
            if let text = decodeID3Text(payload) {
                meta.discNumber = meta.discNumber ?? parseLeadingInt(text)
            }
        case "TYE":
            if let text = decodeID3Text(payload) {
                meta.year = meta.year ?? parseYear(text)
            }
        case "TCO":
            meta.genre = meta.genre ?? decodeID3Text(payload)
        case "ULT":
            meta.embeddedLyrics = meta.embeddedLyrics ?? decodeID3USLT(payload)
        case "PIC":
            parseID3PIC(payload, payloadOffset: payloadOffset, hasFrontCover: &hasFrontCover, into: &meta)
        default:
            break
        }
    }

    private static func parseID3Frame(
        id: String,
        payload: Data.SubSequence,
        payloadOffset: Int,
        hasFrontCover: inout Bool,
        into meta: inout AudioTagMetadata
    ) {
        switch id {
        case "TIT2":
            meta.title = meta.title ?? decodeID3Text(payload)
        case "TPE1":
            meta.artist = meta.artist ?? decodeID3Text(payload)
        case "TPE2":
            meta.albumArtist = meta.albumArtist ?? decodeID3Text(payload)
        case "TALB":
            meta.album = meta.album ?? decodeID3Text(payload)
        case "TRCK":
            if let text = decodeID3Text(payload) {
                meta.trackNumber = meta.trackNumber ?? parseLeadingInt(text)
            }
        case "TPOS":
            if let text = decodeID3Text(payload) {
                meta.discNumber = meta.discNumber ?? parseLeadingInt(text)
            }
        case "TYER", "TDRC":
            if let text = decodeID3Text(payload) {
                meta.year = meta.year ?? parseYear(text)
            }
        case "TCON":
            meta.genre = meta.genre ?? decodeID3Text(payload)
        case "TXXX":
            parseID3TXXX(payload, into: &meta)
        case "USLT":
            meta.embeddedLyrics = meta.embeddedLyrics ?? decodeID3USLT(payload)
        case "APIC":
            parseID3APIC(payload, payloadOffset: payloadOffset, hasFrontCover: &hasFrontCover, into: &meta)
        default:
            break
        }
    }

    private static func parseID3TXXX(_ payload: Data.SubSequence, into meta: inout AudioTagMetadata) {
        guard let encodingByte = payload.first else { return }
        let body = payload.dropFirst()
        let parts = splitID3EncodedStrings(body, encodingByte: encodingByte, maxParts: 2)
        guard parts.count == 2 else { return }
        applyTag(key: parts[0].uppercased(), value: parts[1], into: &meta)
    }

    private static func decodeID3USLT(_ payload: Data.SubSequence) -> String? {
        guard payload.count >= 4 else { return nil }
        let encodingByte = payload[payload.startIndex]
        let afterLang = payload.dropFirst(4)
        let parts = splitID3EncodedStrings(afterLang, encodingByte: encodingByte, maxParts: 2)
        if parts.count == 2 {
            return parts[1].isEmpty ? nil : parts[1]
        }
        return parts.first.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func parseID3PIC(
        _ payload: Data.SubSequence,
        payloadOffset: Int,
        hasFrontCover: inout Bool,
        into meta: inout AudioTagMetadata
    ) {
        // ID3v2.2 PIC: encoding (1) + imageFormat (3, e.g. "JPG"/"PNG") + pictureType (1) + description (null-term) + data
        guard payload.count >= 6 else { return }
        let encodingByte = payload[payload.startIndex]
        let fmtStart = payload.startIndex + 1
        let fmtEnd = fmtStart + 3
        let formatStr = (String(data: Data(payload[fmtStart..<fmtEnd]), encoding: .ascii) ?? "JPG").uppercased()
        let mimeType = formatStr == "PNG" ? "image/png" : "image/jpeg"

        let pictureType = payload[fmtEnd]
        var idx = fmtEnd + 1

        let terminatorLen = (encodingByte == 1 || encodingByte == 2) ? 2 : 1
        if terminatorLen == 2 {
            while idx + 1 < payload.endIndex {
                if payload[idx] == 0 && payload[idx + 1] == 0 {
                    idx += 2
                    break
                }
                idx += 2
            }
        } else {
            while idx < payload.endIndex && payload[idx] != 0 {
                idx += 1
            }
            if idx < payload.endIndex { idx += 1 }
        }

        guard idx < payload.endIndex else { return }
        let relativeStart = idx - payload.startIndex
        let fileStart = Int64(payloadOffset + relativeStart)
        let fileEnd = Int64(payloadOffset + payload.count)
        let shouldReplace = meta.coverArtData == nil || (!hasFrontCover && pictureType == 3)
        if shouldReplace {
            meta.coverArtRange = fileStart..<fileEnd
            meta.coverArtMimeType = mimeType
            meta.coverArtData = Data(payload[idx..<payload.endIndex])
            if pictureType == 3 { hasFrontCover = true }
        }
    }

    private static func parseID3APIC(
        _ payload: Data.SubSequence,
        payloadOffset: Int,
        hasFrontCover: inout Bool,
        into meta: inout AudioTagMetadata
    ) {
        guard payload.count >= 4 else { return }
        let encodingByte = payload[payload.startIndex]
        var idx = payload.startIndex + 1

        // Null-terminated ASCII MIME type
        var mimeEnd = idx
        while mimeEnd < payload.endIndex && payload[mimeEnd] != 0 {
            mimeEnd += 1
        }
        let mimeType = String(data: Data(payload[idx..<mimeEnd]), encoding: .ascii) ?? "image/jpeg"
        idx = min(payload.endIndex, mimeEnd + 1)

        // Picture type (1 byte)
        guard idx < payload.endIndex else { return }
        let pictureType = payload[idx]
        idx += 1

        // Null-terminated description
        let terminatorLen = (encodingByte == 1 || encodingByte == 2) ? 2 : 1
        if terminatorLen == 2 {
            while idx + 1 < payload.endIndex {
                if payload[idx] == 0 && payload[idx + 1] == 0 {
                    idx += 2
                    break
                }
                idx += 2
            }
        } else {
            while idx < payload.endIndex && payload[idx] != 0 {
                idx += 1
            }
            if idx < payload.endIndex { idx += 1 }
        }

        guard idx < payload.endIndex else { return }
        let relativeStart = idx - payload.startIndex
        let fileStart = Int64(payloadOffset + relativeStart)
        let fileEnd = Int64(payloadOffset + payload.count)
        let shouldReplace = meta.coverArtData == nil || (!hasFrontCover && pictureType == 3)
        if shouldReplace {
            meta.coverArtRange = fileStart..<fileEnd
            meta.coverArtMimeType = mimeType
            meta.coverArtData = Data(payload[idx..<payload.endIndex])
            if pictureType == 3 { hasFrontCover = true }
        }
    }

    private static func parseID3v1(_ v1: Data.SubSequence, into meta: inout AudioTagMetadata) {
        let base = v1.startIndex
        guard v1.count >= 128,
              v1[base] == 0x54, v1[base + 1] == 0x41, v1[base + 2] == 0x47 else { return } // "TAG"

        func readFixed(_ offset: Int, _ length: Int) -> String? {
            let slice = v1[(base + offset)..<(base + offset + length)]
            let trimmed = Data(slice.prefix(while: { $0 != 0 }))
            let text = String(data: trimmed, encoding: .utf8)
                ?? String(data: trimmed, encoding: .isoLatin1)
            let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (cleaned?.isEmpty == false) ? cleaned : nil
        }

        meta.title = meta.title ?? readFixed(3, 30)
        meta.artist = meta.artist ?? readFixed(33, 30)
        meta.album = meta.album ?? readFixed(63, 30)
        if meta.year == nil, let yearText = readFixed(93, 4) {
            meta.year = parseYear(yearText)
        }
        // ID3v1.1 track number at byte 126 when byte 125 == 0
        if meta.trackNumber == nil, v1[base + 125] == 0, v1[base + 126] != 0 {
            meta.trackNumber = Int(v1[base + 126])
        }
    }

    private static func parseMPEGFrameInfo(
        headerData: Data,
        searchStart: Int,
        fileSize: Int64?,
        into meta: inout AudioTagMetadata
    ) {
        let sampleRates = [44100, 48000, 32000]
        let bitratesV1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]

        var i = max(0, searchStart)
        let limit = min(headerData.count - 4, searchStart + 4096)
        while i <= limit {
            if headerData[i] == 0xFF, (headerData[i + 1] & 0xE0) == 0xE0 {
                let versionBits = (headerData[i + 1] >> 3) & 0x03
                let layerBits = (headerData[i + 1] >> 1) & 0x03
                let bitrateIdx = Int((headerData[i + 2] >> 4) & 0x0F)
                let sampleIdx = Int((headerData[i + 2] >> 2) & 0x03)
                let channelMode = (headerData[i + 3] >> 6) & 0x03

                if versionBits == 3, layerBits == 1, sampleIdx < 3, bitrateIdx > 0, bitrateIdx < 15 {
                    let sr = sampleRates[sampleIdx]
                    let br = bitratesV1L3[bitrateIdx]
                    meta.sampleRate = meta.sampleRate ?? sr
                    meta.bitrate = meta.bitrate ?? br
                    meta.channels = meta.channels ?? (channelMode == 3 ? 1 : 2)
                    if meta.duration == nil, let fileSize, fileSize > Int64(searchStart), br > 0 {
                        let audioBytes = Double(fileSize - Int64(searchStart))
                        meta.duration = (audioBytes * 8.0) / Double(br * 1000)
                    }
                    break
                }
            }
            i += 1
        }
    }

    // MARK: - MP4 / M4A / ALAC Parser

    private static func looksLikeMP4(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        return String(data: Data(data[4..<8]), encoding: .isoLatin1) == "ftyp"
    }

    private static func containsMP4Moov(_ data: Data) -> Bool {
        var cursor = 0
        while cursor + 8 <= data.count {
            let size = Int(readUInt32BE(data, at: cursor))
            let type = String(data: Data(data[(cursor + 4)..<(cursor + 8)]), encoding: .isoLatin1)
            if type == "moov" { return true }
            guard size >= 8 else { break }
            cursor += size
        }
        return false
    }

    /// Parses MP4 `moov` atom from header or tail bytes.
    public static func parseMP4(
        headerData: Data,
        tailData: Data? = nil,
        fileSize: Int64? = nil,
        fallbackExtension: String = "m4a"
    ) -> AudioTagMetadata {
        var meta = AudioTagMetadata(codec: fallbackExtension.uppercased())
        if meta.codec.isEmpty || meta.codec == "M4A" {
            meta.codec = "AAC"
        }

        if let moovRange = findAtom(named: "moov", in: headerData) {
            parseMoovAtom(headerData[moovRange], into: &meta)
        } else if let tailData, let moovOffset = findMoovSignature(in: tailData) {
            let moovSize = Int(readUInt32BE(tailData, at: moovOffset - 4))
            let end = min(tailData.count, (moovOffset - 4) + max(8, moovSize))
            parseMoovAtom(tailData[(moovOffset - 4)..<end], into: &meta)
        }

        if meta.bitrate == nil, let fileSize, fileSize > 0, let duration = meta.duration, duration > 0 {
            meta.bitrate = Int((Double(fileSize) * 8.0 / duration) / 1000.0)
        }

        return meta
    }

    private static func findMoovSignature(in data: Data) -> Int? {
        let target: [UInt8] = [0x6D, 0x6F, 0x6F, 0x76] // "moov"
        guard data.count >= 8 else { return nil }
        for i in 4...(data.count - 4) {
            if data[i] == target[0], data[i + 1] == target[1], data[i + 2] == target[2], data[i + 3] == target[3] {
                return i
            }
        }
        return nil
    }

    private static func locateAtomSpan(named name: String, in data: Data) -> (start: Int64, fullEnd: Int64)? {
        var cursor = 0
        while cursor + 8 <= data.count {
            let rawSize = UInt64(readUInt32BE(data, at: cursor))
            let type = String(data: Data(data[(cursor + 4)..<(cursor + 8)]), encoding: .isoLatin1)
            let atomSize: UInt64
            if rawSize == 1 {
                guard cursor + 16 <= data.count else { break }
                let hi = UInt64(readUInt32BE(data, at: cursor + 8))
                let lo = UInt64(readUInt32BE(data, at: cursor + 12))
                atomSize = (hi << 32) | lo
            } else if rawSize == 0 {
                break
            } else {
                atomSize = rawSize
            }
            guard atomSize >= 8 else { break }
            if type == name {
                return (Int64(cursor), Int64(cursor) + Int64(min(atomSize, UInt64(Int64.max - Int64(cursor)))))
            }
            guard atomSize <= UInt64(data.count - cursor) else { break }
            cursor += Int(atomSize)
        }
        return nil
    }

    private static func findAtom(named name: String, in data: Data) -> Range<Int>? {
        var cursor = 0
        while cursor + 8 <= data.count {
            let rawSize = UInt64(readUInt32BE(data, at: cursor))
            let type = String(data: Data(data[(cursor + 4)..<(cursor + 8)]), encoding: .isoLatin1)
            let atomSize: UInt64
            if rawSize == 1 {
                guard cursor + 16 <= data.count else { break }
                let hi = UInt64(readUInt32BE(data, at: cursor + 8))
                let lo = UInt64(readUInt32BE(data, at: cursor + 12))
                atomSize = (hi << 32) | lo
            } else {
                atomSize = rawSize
            }
            guard atomSize >= 8 else { break }
            let end = min(data.count, cursor + Int(min(atomSize, UInt64(data.count - cursor))))
            if type == name {
                return cursor..<end
            }
            guard atomSize <= UInt64(data.count - cursor) else { break }
            cursor += Int(atomSize)
        }
        return nil
    }

    private static func parseMoovAtom(_ moov: Data.SubSequence, into meta: inout AudioTagMetadata) {
        iterateChildAtoms(in: moov.dropFirst(8)) { type, payload in
            switch type {
            case "mvhd":
                if payload.count >= 20 {
                    let base = payload.startIndex
                    let version = payload[base]
                    if version == 0, payload.count >= 20 {
                        let timescale = readUInt32BE(payload, at: base + 12)
                        let dur = readUInt32BE(payload, at: base + 16)
                        if timescale > 0 {
                            meta.duration = Double(dur) / Double(timescale)
                        }
                    } else if version == 1, payload.count >= 32 {
                        let timescale = readUInt32BE(payload, at: base + 20)
                        let durHigh = UInt64(readUInt32BE(payload, at: base + 24))
                        let durLow = UInt64(readUInt32BE(payload, at: base + 28))
                        let dur = (durHigh << 32) | durLow
                        if timescale > 0 {
                            meta.duration = Double(dur) / Double(timescale)
                        }
                    }
                }
            case "udta":
                parseMP4Udta(payload, into: &meta)
            case "trak":
                parseMP4Trak(payload, into: &meta)
            default:
                break
            }
        }
    }

    private static func parseMP4Trak(_ trak: Data.SubSequence, into meta: inout AudioTagMetadata) {
        iterateChildAtoms(in: trak) { type, payload in
            if type == "mdia" {
                iterateChildAtoms(in: payload) { mdiaType, mdiaPayload in
                    if mdiaType == "minf" {
                        iterateChildAtoms(in: mdiaPayload) { minfType, minfPayload in
                            if minfType == "stbl" {
                                iterateChildAtoms(in: minfPayload) { stblType, stblPayload in
                                    if stblType == "stsd", stblPayload.count >= 16 {
                                        let entryStart = stblPayload.startIndex + 8
                                        if entryStart + 8 <= stblPayload.endIndex,
                                           let format = String(data: Data(stblPayload[(entryStart + 4)..<(entryStart + 8)]), encoding: .isoLatin1) {
                                            if format == "alac" {
                                                meta.codec = "ALAC"
                                            } else if format == "mp4a" {
                                                meta.codec = "AAC"
                                            }
                                        }
                                        if entryStart + 36 <= stblPayload.endIndex {
                                            let channels = Int(readUInt16BE(stblPayload, at: entryStart + 24))
                                            let sampleSize = Int(readUInt16BE(stblPayload, at: entryStart + 26))
                                            let srFixed = readUInt32BE(stblPayload, at: entryStart + 32) >> 16
                                            if channels > 0 { meta.channels = meta.channels ?? channels }
                                            if sampleSize > 0, meta.codec == "ALAC" { meta.bitDepth = meta.bitDepth ?? sampleSize }
                                            if srFixed > 0 { meta.sampleRate = meta.sampleRate ?? Int(srFixed) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func parseMP4Udta(_ udta: Data.SubSequence, into meta: inout AudioTagMetadata) {
        iterateChildAtoms(in: udta) { type, payload in
            if type == "meta", payload.count > 4 {
                iterateChildAtoms(in: payload.dropFirst(4)) { metaType, metaPayload in
                    if metaType == "ilst" {
                        parseMP4Ilst(metaPayload, into: &meta)
                    }
                }
            }
        }
    }

    private static func parseMP4Ilst(_ ilst: Data.SubSequence, into meta: inout AudioTagMetadata) {
        iterateChildAtoms(in: ilst) { type, payload in
            var dataValue: Data.SubSequence?
            var freeformName: String?
            var coverCandidates: [(data: Data, complete: Bool)] = []

            iterateChildAtomsWithCompleteness(in: payload) { childType, childPayload, complete in
                if childType == "data", childPayload.count > 8 {
                    let sliced = childPayload.dropFirst(8)
                    if type == "covr" {
                        coverCandidates.append((Data(sliced), complete))
                    } else if dataValue == nil {
                        dataValue = sliced
                    }
                } else if childType == "name", childPayload.count > 4 {
                    freeformName = String(data: Data(childPayload.dropFirst(4)), encoding: .utf8)
                }
            }

            if type == "covr" {
                if !coverCandidates.isEmpty {
                    meta.coverArtCandidateSizes.append(contentsOf: coverCandidates.map { $0.data.count })
                    // Apple MP4 spec: prefer the FIRST complete `data` atom (primary album cover),
                    // never blindly overwriting it with trailing artist/promo photos.
                    if meta.coverArtData == nil,
                       let firstComplete = coverCandidates.first(where: { $0.complete && !$0.data.isEmpty }) {
                        meta.coverArtData = firstComplete.data
                    }
                }
                return
            }

            guard let valueBytes = dataValue else { return }
            let rawText = String(data: Data(valueBytes), encoding: .utf8)
                ?? String(data: Data(valueBytes), encoding: .isoLatin1)
            let text = rawText?.trimmingCharacters(in: .whitespacesAndNewlines)

            switch type {
            case "©nam": meta.title = meta.title ?? text
            case "©ART": meta.artist = meta.artist ?? text
            case "aART": meta.albumArtist = meta.albumArtist ?? text
            case "©alb": meta.album = meta.album ?? text
            case "©gen", "gnre": meta.genre = meta.genre ?? text
            case "©day": if let text { meta.year = meta.year ?? parseYear(text) }
            case "©lyr": meta.embeddedLyrics = meta.embeddedLyrics ?? text
            case "trkn":
                if valueBytes.count >= 4 {
                    let track = Int(readUInt16BE(valueBytes, at: valueBytes.startIndex + 2))
                    if track > 0 { meta.trackNumber = meta.trackNumber ?? track }
                }
            case "disk":
                if valueBytes.count >= 4 {
                    let disc = Int(readUInt16BE(valueBytes, at: valueBytes.startIndex + 2))
                    if disc > 0 { meta.discNumber = meta.discNumber ?? disc }
                }
            case "----":
                if let freeformName, let text {
                    applyTag(key: freeformName.uppercased(), value: text, into: &meta)
                }
            default:
                break
            }
        }
    }

    private static func iterateChildAtoms(
        in data: Data.SubSequence,
        visitor: (_ type: String, _ payload: Data.SubSequence) -> Void
    ) {
        iterateChildAtomsWithCompleteness(in: data) { type, payload, _ in
            visitor(type, payload)
        }
    }

    private static func iterateChildAtomsWithCompleteness(
        in data: Data.SubSequence,
        visitor: (_ type: String, _ payload: Data.SubSequence, _ isComplete: Bool) -> Void
    ) {
        var cursor = data.startIndex
        while cursor + 8 <= data.endIndex {
            let size = Int(readUInt32BE(data, at: cursor))
            // Use ISO-8859-1 so MP4 fourCCs containing 0xA9 ('©' in ©nam/©ART/©alb/©gen/©day/©lyr) decode properly.
            let type = String(data: Data(data[(cursor + 4)..<(cursor + 8)]), encoding: .isoLatin1) ?? ""
            guard size >= 8 else { break }
            let expectedEnd = cursor + size
            let isComplete = expectedEnd <= data.endIndex
            let end = min(data.endIndex, expectedEnd)
            visitor(type, data[(cursor + 8)..<end], isComplete)
            if !isComplete { break }
            cursor = expectedEnd
        }
    }

    // MARK: - Tag Mapping & Binary Helpers

    private static func applyTag(key: String, value: String, into meta: inout AudioTagMetadata) {
        guard !value.isEmpty else { return }
        switch key {
        case "TITLE":
            meta.title = meta.title ?? value
        case "ARTIST":
            meta.artist = meta.artist ?? value
        case "ALBUMARTIST", "ALBUM ARTIST":
            meta.albumArtist = meta.albumArtist ?? value
        case "ALBUM":
            meta.album = meta.album ?? value
        case "TRACKNUMBER":
            meta.trackNumber = meta.trackNumber ?? parseLeadingInt(value)
        case "DISCNUMBER":
            meta.discNumber = meta.discNumber ?? parseLeadingInt(value)
        case "DATE", "YEAR":
            meta.year = meta.year ?? parseYear(value)
        case "GENRE":
            meta.genre = meta.genre ?? value
        case "REPLAYGAIN_TRACK_GAIN":
            meta.replayGainTrackDB = meta.replayGainTrackDB ?? parseReplayGainDB(value)
        case "REPLAYGAIN_ALBUM_GAIN":
            meta.replayGainAlbumDB = meta.replayGainAlbumDB ?? parseReplayGainDB(value)
        case "LYRICS", "UNSYNCEDLYRICS":
            meta.embeddedLyrics = meta.embeddedLyrics ?? value
        default:
            break
        }
    }

    private static func decodeID3Text(_ payload: Data.SubSequence) -> String? {
        guard let encodingByte = payload.first else { return nil }
        let body = payload.dropFirst()
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0"))
        let decoded = splitID3EncodedStrings(body, encodingByte: encodingByte, maxParts: 1).first?
            .trimmingCharacters(in: trimSet)
        return (decoded?.isEmpty == false) ? decoded : nil
    }

    private static func splitID3EncodedStrings(
        _ data: Data.SubSequence,
        encodingByte: UInt8,
        maxParts: Int
    ) -> [String] {
        var results: [String] = []
        let isUTF16 = (encodingByte == 1 || encodingByte == 2)
        let encoding: String.Encoding
        switch encodingByte {
        case 0: encoding = .isoLatin1
        case 1: encoding = .utf16
        case 2: encoding = .utf16BigEndian
        default: encoding = .utf8
        }

        var start = data.startIndex
        while start < data.endIndex && results.count < maxParts - 1 {
            var sep = start
            var found = false
            if isUTF16 {
                while sep + 1 < data.endIndex {
                    if data[sep] == 0 && data[sep + 1] == 0 {
                        found = true
                        break
                    }
                    sep += 2
                }
            } else {
                while sep < data.endIndex {
                    if data[sep] == 0 {
                        found = true
                        break
                    }
                    sep += 1
                }
            }

            let slice = Data(data[start..<(found ? sep : data.endIndex)])
            results.append(String(data: slice, encoding: encoding) ?? "")
            if !found { return results }
            start = sep + (isUTF16 ? 2 : 1)
        }

        if start <= data.endIndex {
            var tail = data[start..<data.endIndex]
            if isUTF16 {
                // Only strip trailing 2-byte UTF-16 null terminators (0x00 0x00).
                // Stripping single 0x00 bytes destroys the high byte of trailing UTF-16LE ASCII characters
                // (e.g. "My Heart Will Go On" ending in 0x6E 0x00 became "My Heart Will Go O").
                if tail.count % 2 == 1, tail.last == 0 {
                    tail = tail.dropLast()
                }
                while tail.count >= 2 {
                    let secondLast = tail.index(tail.endIndex, offsetBy: -2)
                    if tail[secondLast] == 0 && tail[tail.index(before: tail.endIndex)] == 0 {
                        tail = tail.dropLast(2)
                    } else {
                        break
                    }
                }
            } else {
                while tail.last == 0 {
                    tail = tail.dropLast()
                }
            }
            if let str = String(data: Data(tail), encoding: encoding) {
                results.append(str)
            }
        }
        return results
    }

    private static func parseLeadingInt(_ text: String) -> Int? {
        let head = text.split(separator: "/").first.map(String.init) ?? text
        return Int(head.trimmingCharacters(in: .whitespaces))
    }

    private static func parseYear(_ text: String) -> Int? {
        let digits = text.prefix(4)
        return digits.count == 4 ? Int(digits) : nil
    }

    private static func parseReplayGainDB(_ text: String) -> Double? {
        let cleaned = text
            .replacingOccurrences(of: "dB", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(cleaned)
    }

    private static func readUInt16BE(_ data: Data.SubSequence, at index: Int) -> UInt16 {
        (UInt16(data[index]) << 8) | UInt16(data[index + 1])
    }

    private static func readUInt32BE(_ data: Data, at index: Int) -> UInt32 {
        (UInt32(data[index]) << 24)
            | (UInt32(data[index + 1]) << 16)
            | (UInt32(data[index + 2]) << 8)
            | UInt32(data[index + 3])
    }

    private static func readUInt32LE(_ data: Data.SubSequence, at index: Int) -> UInt32 {
        UInt32(data[index])
            | (UInt32(data[index + 1]) << 8)
            | (UInt32(data[index + 2]) << 16)
            | (UInt32(data[index + 3]) << 24)
    }

    private static func readSyncSafeInt(_ data: Data, at index: Int) -> Int {
        ((Int(data[index]) & 0x7F) << 21)
            | ((Int(data[index + 1]) & 0x7F) << 14)
            | ((Int(data[index + 2]) & 0x7F) << 7)
            | (Int(data[index + 3]) & 0x7F)
    }
}

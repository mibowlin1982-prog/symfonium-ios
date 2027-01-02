import Core
import CoreFoundation
import Foundation

/// A single virtual audio track parsed from a `.cue` sheet.
public struct CueSheetTrack: Sendable, Equatable {
    public let trackNumber: Int
    public let title: String
    public let performer: String?
    public let referencedFileName: String
    public let fileType: String?
    public let pregapStartTime: TimeInterval?
    public let startTime: TimeInterval
    public let endTime: TimeInterval?

    public var duration: TimeInterval? {
        guard let endTime, endTime >= startTime else { return nil }
        return endTime - startTime
    }

    public init(
        trackNumber: Int,
        title: String,
        performer: String? = nil,
        referencedFileName: String,
        fileType: String? = nil,
        pregapStartTime: TimeInterval? = nil,
        startTime: TimeInterval,
        endTime: TimeInterval? = nil
    ) {
        self.trackNumber = trackNumber
        self.title = title
        self.performer = performer
        self.referencedFileName = referencedFileName
        self.fileType = fileType
        self.pregapStartTime = pregapStartTime
        self.startTime = startTime
        self.endTime = endTime
    }
}

/// Parsed album metadata and virtual tracks extracted from a `.cue` sheet.
public struct CueSheet: Sendable, Equatable {
    public let performer: String?
    public let title: String?
    public let genre: String?
    public let year: Int?
    public let referencedFiles: [String]
    public let tracks: [CueSheetTrack]

    public init(
        performer: String? = nil,
        title: String? = nil,
        genre: String? = nil,
        year: Int? = nil,
        referencedFiles: [String],
        tracks: [CueSheetTrack]
    ) {
        self.performer = performer
        self.title = title
        self.genre = genre
        self.year = year
        self.referencedFiles = referencedFiles
        self.tracks = tracks
    }
}

/// Parses `.cue` sheets with automatic encoding detection (UTF-8, UTF-16, Big5, GB18030, Shift-JIS, Latin-1)
/// and resolves referenced lossless image files (`.flac`, `.wav`, `.ape`, etc.) inside a remote folder.
public enum CueSheetParser {
    private static let fallbackStemExtensions: [String] = [
        "flac", "wav", "ape", "alac", "wv", "aiff", "aif", "m4a"
    ]

    /// Decodes raw `.cue` bytes handling BOMs, UTF-8, and common CJK legacy encodings (Big5 / GB18030 / Shift-JIS).
    public static func decodeText(from data: Data) -> String {
        guard !data.isEmpty else { return "" }

        // 1. BOM checks
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
            if let str = String(data: data.dropFirst(3), encoding: .utf8) {
                return str
            }
        }
        if data.count >= 2 && data[0] == 0xFF && data[1] == 0xFE {
            if let str = String(data: data, encoding: .utf16LittleEndian) {
                return str
            }
        }
        if data.count >= 2 && data[0] == 0xFE && data[1] == 0xFF {
            if let str = String(data: data, encoding: .utf16BigEndian) {
                return str
            }
        }

        // 2. Strict UTF-8
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        // 3. Common CJK & Western legacy encodings used in CD ripper CUE sheets
        let cfEncodings: [CFStringEncodings] = [
            .big5,
            .dosChineseTrad,
            .GB_18030_2000,
            .shiftJIS,
            .dosJapanese
        ]
        for cfEnc in cfEncodings {
            let nsEncoding = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEnc.rawValue))
            )
            if let decoded = String(data: data, encoding: nsEncoding), !decoded.isEmpty {
                return decoded
            }
        }

        // 4. Final fallback
        return String(data: data, encoding: .isoLatin1)
            ?? String(decoding: data, as: UTF8.self)
    }

    /// Parses raw `.cue` data into a `CueSheet`, returning `nil` if no audio tracks with valid `INDEX 01` exist.
    public static func parse(data: Data, fallbackAlbumTitle: String? = nil) -> CueSheet? {
        let text = decodeText(from: data)
        return parse(text: text, fallbackAlbumTitle: fallbackAlbumTitle)
    }

    /// Parses decoded `.cue` sheet text into a `CueSheet`.
    public static func parse(text: String, fallbackAlbumTitle: String? = nil) -> CueSheet? {
        var albumPerformer: String?
        var albumTitle: String?
        var genre: String?
        var year: Int?

        var currentFileName: String?
        var currentFileType: String?
        var referencedFiles: [String] = []
        var referencedFileSet = Set<String>()

        struct PendingTrack {
            let trackNumber: Int
            var isAudio: Bool
            var title: String?
            var performer: String?
            var referencedFileName: String
            var fileType: String?
            var index00: TimeInterval?
            var index01: TimeInterval?
        }

        var pendingTracks: [PendingTrack] = []
        var activeTrack: PendingTrack?

        func finalizeActiveTrack() {
            guard let track = activeTrack else { return }
            activeTrack = nil
            if track.isAudio && track.index01 != nil && !track.referencedFileName.isEmpty {
                pendingTracks.append(track)
            }
        }

        let lines = text.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let upper = line.uppercased()

            if upper.hasPrefix("REM ") {
                let remBody = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                let remUpper = remBody.uppercased()
                if remUpper.hasPrefix("GENRE ") {
                    let value = unquote(String(remBody.dropFirst(6)))
                    if !value.isEmpty { genre = value }
                } else if remUpper.hasPrefix("DATE ") {
                    let value = unquote(String(remBody.dropFirst(5)))
                    if let parsedYear = extractYear(from: value) {
                        year = parsedYear
                    }
                }
                continue
            }

            if upper.hasPrefix("FILE ") {
                finalizeActiveTrack()
                let rest = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                let parsed = parseFileDirective(rest)
                if !parsed.fileName.isEmpty {
                    currentFileName = parsed.fileName
                    currentFileType = parsed.fileType
                    let dedupKey = parsed.fileName.lowercased()
                    if referencedFileSet.insert(dedupKey).inserted {
                        referencedFiles.append(parsed.fileName)
                    }
                }
                continue
            }

            if upper.hasPrefix("TRACK ") {
                finalizeActiveTrack()
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                guard parts.count >= 3, let number = Int(parts[1]) else { continue }
                let typeToken = parts[2].uppercased()
                activeTrack = PendingTrack(
                    trackNumber: number,
                    isAudio: typeToken == "AUDIO",
                    title: nil,
                    performer: nil,
                    referencedFileName: currentFileName ?? "",
                    fileType: currentFileType,
                    index00: nil,
                    index01: nil
                )
                continue
            }

            if upper.hasPrefix("TITLE ") {
                let value = unquote(String(line.dropFirst(6)))
                if activeTrack != nil {
                    activeTrack?.title = value.isEmpty ? nil : value
                } else if albumTitle == nil && !value.isEmpty {
                    albumTitle = value
                }
                continue
            }

            if upper.hasPrefix("PERFORMER ") {
                let value = unquote(String(line.dropFirst(10)))
                if activeTrack != nil {
                    activeTrack?.performer = value.isEmpty ? nil : value
                } else if albumPerformer == nil && !value.isEmpty {
                    albumPerformer = value
                }
                continue
            }

            if upper.hasPrefix("INDEX ") {
                guard activeTrack != nil else { continue }
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                guard parts.count >= 3,
                      let indexNum = Int(parts[1]),
                      let seconds = parseCueTimestamp(String(parts[2])) else {
                    continue
                }
                if indexNum == 0 {
                    activeTrack?.index00 = seconds
                } else if indexNum == 1 {
                    activeTrack?.index01 = seconds
                }
                continue
            }
        }
        finalizeActiveTrack()

        guard !pendingTracks.isEmpty else { return nil }

        // Compute endTime for consecutive tracks referencing the same image file.
        var finalizedTracks: [CueSheetTrack] = []
        finalizedTracks.reserveCapacity(pendingTracks.count)

        for idx in pendingTracks.indices {
            let current = pendingTracks[idx]
            guard let start = current.index01 else { continue }

            var endTime: TimeInterval?
            if idx + 1 < pendingTracks.count {
                let next = pendingTracks[idx + 1]
                if next.referencedFileName.lowercased() == current.referencedFileName.lowercased(),
                   let nextStart = next.index01,
                   nextStart > start {
                    endTime = nextStart
                }
            }

            let resolvedTitle = current.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalTitle = (resolvedTitle?.isEmpty == false ? resolvedTitle! : String(format: "Track %02d", current.trackNumber))
            finalizedTracks.append(CueSheetTrack(
                trackNumber: current.trackNumber,
                title: finalTitle,
                performer: current.performer,
                referencedFileName: current.referencedFileName,
                fileType: current.fileType,
                pregapStartTime: current.index00,
                startTime: start,
                endTime: endTime
            ))
        }

        guard !finalizedTracks.isEmpty else { return nil }

        let cleanedFallback = fallbackAlbumTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAlbumTitle = albumTitle ?? (cleanedFallback?.isEmpty == false ? cleanedFallback : nil)

        return CueSheet(
            performer: albumPerformer,
            title: resolvedAlbumTitle,
            genre: genre,
            year: year,
            referencedFiles: referencedFiles,
            tracks: finalizedTracks
        )
    }

    /// Parses a CUE timestamp (`MM:SS:FF`, 75 frames per second) into seconds.
    public static func parseCueTimestamp(_ raw: String) -> TimeInterval? {
        let components = raw.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard components.count == 3,
              let minutes = Int(components[0]),
              let seconds = Int(components[1]),
              let frames = Int(components[2]),
              minutes >= 0, seconds >= 0, frames >= 0, frames < 75 else {
            return nil
        }
        return Double(minutes * 60 + seconds) + (Double(frames) / 75.0)
    }

    /// Resolves a `.cue` `FILE` reference against the entries of the same directory.
    /// Matches exact name first (case- & NFC/NFD-insensitive), then falls back to matching
    /// the same filename stem with lossless extensions (handles `.cue` referencing `.wav` when
    /// the actual file on NAS was compressed to `.flac` or `.ape`).
    public static func resolveImageEntry(
        referencedFileName: String,
        in entries: [RemoteScanEntry],
        allowedExtensions: Set<String> = SynologyExclusionFilter.supportedAudioExtensions
    ) -> RemoteScanEntry? {
        let fileName = (referencedFileName.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        guard !fileName.isEmpty else { return nil }

        let audioEntries = entries.filter { !$0.isDirectory && allowedExtensions.contains(($0.name as NSString).pathExtension.lowercased()) }
        guard !audioEntries.isEmpty else { return nil }

        let targetNFC = fileName.precomposedStringWithCanonicalMapping.lowercased()
        let targetNFD = fileName.decomposedStringWithCanonicalMapping.lowercased()

        // 1. Exact filename match (case- and Unicode-normalization-insensitive).
        if let exact = audioEntries.first(where: { entry in
            let nfc = entry.name.precomposedStringWithCanonicalMapping.lowercased()
            let nfd = entry.name.decomposedStringWithCanonicalMapping.lowercased()
            return nfc == targetNFC || nfd == targetNFD || nfc == targetNFD
        }) {
            return exact
        }

        // 2. Same stem with lossless extension fallback (e.g. album.wav -> album.flac / album.ape).
        let targetStem = (fileName as NSString).deletingPathExtension
            .precomposedStringWithCanonicalMapping
            .lowercased()
        guard !targetStem.isEmpty else { return nil }

        for ext in fallbackStemExtensions {
            if let stemMatch = audioEntries.first(where: { entry in
                let entryExt = (entry.name as NSString).pathExtension.lowercased()
                let entryStem = (entry.name as NSString).deletingPathExtension
                    .precomposedStringWithCanonicalMapping
                    .lowercased()
                return entryExt == ext && entryStem == targetStem
            }) {
                return stemMatch
            }
        }

        return nil
    }

    // MARK: - Helpers

    private static func parseFileDirective(_ body: String) -> (fileName: String, fileType: String?) {
        let trimmed = body.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("\"") {
            let afterOpening = trimmed.dropFirst()
            if let closingIdx = afterOpening.lastIndex(of: "\"") {
                let fileName = String(afterOpening[..<closingIdx]).trimmingCharacters(in: .whitespaces)
                let remainder = String(afterOpening[afterOpening.index(after: closingIdx)...])
                    .trimmingCharacters(in: .whitespaces)
                let fileType = remainder.isEmpty ? nil : remainder.uppercased()
                return (fileName, fileType)
            }
        }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
        guard let first = parts.first else { return ("", nil) }
        let fileType = parts.count >= 2 ? parts.last.map { String($0).uppercased() } : nil
        return (String(first), fileType)
    }

    private static func unquote(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractYear(from raw: String) -> Int? {
        let digits = raw.prefix(while: { $0.isNumber })
        if digits.count >= 4, let year = Int(digits.prefix(4)), (1900...2100).contains(year) {
            return year
        }
        if let regex = try? NSRegularExpression(pattern: "(19|20)\\d{2}"),
           let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
           let range = Range(match.range, in: raw) {
            return Int(raw[range])
        }
        return nil
    }
}

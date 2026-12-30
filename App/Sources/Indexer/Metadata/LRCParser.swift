import Core
import Foundation
import RemoteProviders

#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// A single parsed lyric line with optional playback timestamp in seconds.
public struct LyricLine: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: TimeInterval
    public let text: String

    public init(id: UUID = UUID(), timestamp: TimeInterval, text: String) {
        self.id = id
        self.timestamp = max(0, timestamp)
        self.text = text
    }
}

/// Origin of resolved lyrics.
public enum LyricSource: String, Sendable, Codable, Equatable {
    case embedded
    case lrcSidecar
    case txtSidecar
}

/// Complete parsed lyrics payload for a track.
public struct ParsedLyrics: Sendable, Codable, Equatable {
    public let lines: [LyricLine]
    public let isSynced: Bool
    public let offsetMilliseconds: Int
    public let source: LyricSource

    public init(
        lines: [LyricLine],
        isSynced: Bool,
        offsetMilliseconds: Int = 0,
        source: LyricSource
    ) {
        self.lines = lines
        self.isSynced = isSynced
        self.offsetMilliseconds = offsetMilliseconds
        self.source = source
    }
}

/// Resolves and parses embedded, `.lrc`, and `.txt` lyrics with NFC/NFD Unicode matching
/// and UTF-8 / Big5 / Shift-JIS encoding fallback.
public struct LRCParser: Sendable {
    public init() {}

    /// Resolves lyrics in priority order:
    /// (1) embedded synced/unsynced tags -> (2) remote `.lrc` sidecar matching audio basename
    /// with NFC/NFD Unicode normalization -> (3) `.txt` sidecar.
    public static func resolveLyrics(
        audioPath: String,
        embeddedLyrics: String? = nil,
        directoryEntries: [RemoteFileEntry] = [],
        provider: (any RemoteMediaProvider)? = nil,
        maxSidecarBytes: Int = 512 * 1024
    ) async -> ParsedLyrics? {
        // Priority 1: Embedded lyrics
        if let embeddedLyrics, !embeddedLyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return parse(text: embeddedLyrics, source: .embedded)
        }

        // Priority 2: Remote .lrc sidecar
        if let lrcEntry = findSidecarFile(forAudioPath: audioPath, extension: "lrc", in: directoryEntries),
           let provider {
            let length = Int(min(Int64(maxSidecarBytes), max(1, lrcEntry.size ?? Int64(maxSidecarBytes))))
            if let data = try? await provider.readRange(path: lrcEntry.path, offset: 0, length: length),
               let parsed = parse(data: data, source: .lrcSidecar) {
                return parsed
            }
        }

        // Priority 3: Remote .txt sidecar
        if let txtEntry = findSidecarFile(forAudioPath: audioPath, extension: "txt", in: directoryEntries),
           let provider {
            let length = Int(min(Int64(maxSidecarBytes), max(1, txtEntry.size ?? Int64(maxSidecarBytes))))
            if let data = try? await provider.readRange(path: txtEntry.path, offset: 0, length: length),
               let parsed = parse(data: data, source: .txtSidecar) {
                return parsed
            }
        }

        return nil
    }

    /// Finds a sidecar file in `entries` matching `audioPath`'s basename and target `extension`
    /// using NFC and NFD Unicode canonical equivalence for CJK filenames.
    public static func findSidecarFile(
        forAudioPath audioPath: String,
        extension targetExtension: String,
        in entries: [RemoteFileEntry]
    ) -> RemoteFileEntry? {
        let audioFilename = (audioPath as NSString).lastPathComponent
        let audioBasename = (audioFilename as NSString).deletingPathExtension
        let targetNFC = "\(audioBasename).\(targetExtension)".precomposedStringWithCanonicalMapping.lowercased()
        let targetNFD = "\(audioBasename).\(targetExtension)".decomposedStringWithCanonicalMapping.lowercased()

        return entries.first { entry in
            guard !entry.isDirectory else { return false }
            let entryNFC = entry.name.precomposedStringWithCanonicalMapping.lowercased()
            let entryNFD = entry.name.decomposedStringWithCanonicalMapping.lowercased()
            return entryNFC == targetNFC || entryNFD == targetNFD || entryNFC == targetNFD
        }
    }

    /// Decodes raw lyric bytes using UTF-8 -> Big5 -> Shift-JIS -> UTF-16 -> ISO-8859-1 fallback,
    /// then parses timestamps and `[offset:...]` tags.
    public static func parse(data: Data, source: LyricSource = .lrcSidecar) -> ParsedLyrics? {
        guard let decoded = decodeText(from: data) else { return nil }
        return parse(text: decoded, source: source)
    }

    /// Decodes raw data into a `String` trying UTF-8, Big5, Shift-JIS, UTF-16, and ISO-8859-1.
    public static func decodeText(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }

        // Strip UTF-8 BOM if present.
        let payload: Data
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            payload = Data(data.dropFirst(3))
        } else {
            payload = data
        }

        if let utf8 = String(data: payload, encoding: .utf8) {
            return utf8
        }

        #if canImport(CoreFoundation)
        let big5Encoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.big5.rawValue)
            )
        )
        if let big5 = String(data: payload, encoding: big5Encoding) {
            return big5
        }
        #endif

        if let shiftJIS = String(data: payload, encoding: .shiftJIS) {
            return shiftJIS
        }

        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }

        return String(data: payload, encoding: .isoLatin1)
    }

    /// Parses LRC or plain text into a sorted `ParsedLyrics` structure.
    /// Supports multi-timestamp lines (`[00:12.34][01:05.20]Lyric`) and `[offset:+500]` tags.
    public static func parse(text: String, source: LyricSource = .lrcSidecar) -> ParsedLyrics {
        let normalizedNewlines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalizedNewlines.components(separatedBy: "\n")

        var offsetMs = 0
        var syncedEntries: [(timestamp: TimeInterval, text: String)] = []
        var plainLines: [String] = []

        for rawLine in rawLines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // Check for [offset:+500] / [offset:-250]
            if let parsedOffset = parseOffsetTag(line) {
                offsetMs = parsedOffset
                continue
            }

            // Extract all leading/inline [mm:ss.xx] timestamps
            let (timestamps, lyricText) = extractTimestamps(from: line)
            if !timestamps.isEmpty {
                for ts in timestamps {
                    syncedEntries.append((timestamp: ts, text: lyricText))
                }
            } else if !isMetadataTagLine(line) {
                plainLines.append(line)
            }
        }

        if !syncedEntries.isEmpty {
            let offsetSeconds = Double(offsetMs) / 1000.0
            let sorted = syncedEntries
                .map { entry in
                    LyricLine(
                        timestamp: max(0, entry.timestamp + offsetSeconds),
                        text: entry.text
                    )
                }
                .sorted { $0.timestamp < $1.timestamp }
            return ParsedLyrics(
                lines: sorted,
                isSynced: true,
                offsetMilliseconds: offsetMs,
                source: source
            )
        }

        let unsynced = plainLines.enumerated().map { index, text in
            LyricLine(timestamp: TimeInterval(index), text: text)
        }
        return ParsedLyrics(
            lines: unsynced,
            isSynced: false,
            offsetMilliseconds: offsetMs,
            source: source
        )
    }

    // MARK: - Private Parsing Helpers

    private static func parseOffsetTag(_ line: String) -> Int? {
        let lower = line.lowercased()
        guard lower.hasPrefix("[offset:") && lower.hasSuffix("]") else { return nil }
        let start = lower.index(lower.startIndex, offsetBy: 8)
        let end = lower.index(before: lower.endIndex)
        let valueText = lower[start..<end].trimmingCharacters(in: .whitespaces)
        return Int(valueText)
    }

    private static func isMetadataTagLine(_ line: String) -> Bool {
        guard line.hasPrefix("[") && line.hasSuffix("]") else { return false }
        let inner = line.dropFirst().dropLast()
        guard let colonIndex = inner.firstIndex(of: ":") else { return false }
        let tag = inner[..<colonIndex].lowercased()
        return ["ti", "ar", "al", "au", "by", "length", "re", "ve"].contains(tag)
    }

    private static func extractTimestamps(from line: String) -> (timestamps: [TimeInterval], text: String) {
        var timestamps: [TimeInterval] = []
        var cursor = line.startIndex

        while cursor < line.endIndex, line[cursor] == "[" {
            guard let closeIdx = line[cursor...].firstIndex(of: "]") else { break }
            let token = String(line[line.index(after: cursor)..<closeIdx])
            guard let seconds = parseTimestampToken(token) else {
                // Stop if we hit a non-timestamp bracket tag.
                break
            }
            timestamps.append(seconds)
            cursor = line.index(after: closeIdx)
        }

        let remainingText = String(line[cursor...]).trimmingCharacters(in: .whitespaces)
        return (timestamps, remainingText)
    }

    private static func parseTimestampToken(_ token: String) -> TimeInterval? {
        let parts = token.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let minutes = Double(parts[0]),
              minutes >= 0 else {
            return nil
        }

        let secParts = parts[1].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let wholeSeconds = Double(secParts[0]), wholeSeconds >= 0 else {
            return nil
        }

        var fraction: Double = 0
        if secParts.count == 2 {
            let fracStr = String(secParts[1])
            guard let fracVal = Double(fracStr) else { return nil }
            let divisor = pow(10.0, Double(fracStr.count))
            fraction = fracVal / divisor
        }

        return (minutes * 60.0) + wholeSeconds + fraction
    }
}

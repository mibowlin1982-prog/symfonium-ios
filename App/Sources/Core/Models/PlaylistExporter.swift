import Foundation

/// Supported playlist export formats for sharing or backup.
public enum PlaylistExportFormat: String, Sendable, CaseIterable, Identifiable {
    case m3u8
    case json

    public var id: String { rawValue }

    public var fileExtension: String { rawValue }

    public var displayName: String {
        switch self {
        case .m3u8: return "M3U8"
        case .json: return "JSON"
        }
    }
}

/// Structured JSON representation of an exported playlist.
public struct ExportedPlaylistDocument: Sendable, Codable, Equatable {
    public struct ExportedTrack: Sendable, Codable, Equatable {
        public let title: String
        public let artist: String
        public let album: String?
        public let duration: TimeInterval
        public let relativePath: String
        public let format: String
        public let bitrate: Int?

        public init(
            title: String,
            artist: String,
            album: String?,
            duration: TimeInterval,
            relativePath: String,
            format: String,
            bitrate: Int?
        ) {
            self.title = title
            self.artist = artist
            self.album = album
            self.duration = duration
            self.relativePath = relativePath
            self.format = format
            self.bitrate = bitrate
        }
    }

    public let name: String
    public let description: String?
    public let exportedAt: Date
    public let trackCount: Int
    public let totalDuration: TimeInterval
    public let tracks: [ExportedTrack]

    public init(
        name: String,
        description: String? = nil,
        exportedAt: Date = Date(),
        tracks: [ExportedTrack]
    ) {
        self.name = name
        self.description = description
        self.exportedAt = exportedAt
        self.trackCount = tracks.count
        self.totalDuration = tracks.reduce(0.0) { $0 + max(0, $1.duration) }
        self.tracks = tracks
    }
}

/// Exports playlists into portable UTF-8 `.m3u8` and structured `.json` formats,
/// and safely writes temporary files suitable for `ShareLink` / `UIActivityViewController`.
public enum PlaylistExporter {
    /// Generates an extended UTF-8 M3U8 playlist string (`#EXTM3U`, `#PLAYLIST:`, `#EXTINF:`).
    public static func exportM3U8(name: String, tracks: [Track]) -> String {
        var lines: [String] = [
            "#EXTM3U",
            "#PLAYLIST:\(sanitizeSingleLine(name))"
        ]
        lines.reserveCapacity(2 + tracks.count * 2)

        for track in tracks {
            let durationSeconds = max(0, Int(track.duration.rounded()))
            let artist = sanitizeSingleLine(track.artistName)
            let title = sanitizeSingleLine(track.title)
            let display = artist.isEmpty ? title : "\(artist) - \(title)"
            let path = sanitizeSingleLine(track.filePath)
            lines.append("#EXTINF:\(durationSeconds),\(display)")
            lines.append(path)
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Generates an extended UTF-8 M3U8 playlist string for a `Playlist` model.
    public static func exportM3U8(playlist: Playlist, tracks: [Track]) -> String {
        exportM3U8(name: playlist.name, tracks: tracks)
    }

    /// Builds a structured `ExportedPlaylistDocument` ready for JSON encoding or inspection.
    public static func makeJSONDocument(
        name: String,
        description: String? = nil,
        tracks: [Track],
        exportedAt: Date = Date()
    ) -> ExportedPlaylistDocument {
        let exportedTracks = tracks.map { track in
            ExportedPlaylistDocument.ExportedTrack(
                title: track.title,
                artist: track.artistName,
                album: track.albumTitle,
                duration: max(0, track.duration),
                relativePath: track.filePath,
                format: track.audioFormat,
                bitrate: track.bitrate
            )
        }
        return ExportedPlaylistDocument(
            name: name,
            description: description,
            exportedAt: exportedAt,
            tracks: exportedTracks
        )
    }

    /// Generates pretty-printed UTF-8 JSON `Data` for the given playlist metadata and tracks.
    public static func exportJSON(
        name: String,
        description: String? = nil,
        tracks: [Track],
        exportedAt: Date = Date()
    ) throws -> Data {
        let document = makeJSONDocument(
            name: name,
            description: description,
            tracks: tracks,
            exportedAt: exportedAt
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(document)
    }

    /// Generates pretty-printed UTF-8 JSON `Data` for a `Playlist` model.
    public static func exportJSON(
        playlist: Playlist,
        tracks: [Track],
        exportedAt: Date = Date()
    ) throws -> Data {
        try exportJSON(
            name: playlist.name,
            description: playlist.description,
            tracks: tracks,
            exportedAt: exportedAt
        )
    }

    /// Writes an exported playlist file safely to a temporary directory and returns its `URL`
    /// for use with `ShareLink` or `UIActivityViewController`.
    public static func writeTemporaryFile(
        name: String,
        description: String? = nil,
        tracks: [Track],
        format: PlaylistExportFormat,
        exportedAt: Date = Date(),
        baseDirectory: URL? = nil
    ) throws -> URL {
        let root = baseDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaylistExports", isDirectory: true)
        let runDirectory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)

        let safeBaseName = sanitizedFilename(for: name)
        let fileURL = runDirectory.appendingPathComponent("\(safeBaseName).\(format.fileExtension)")

        let data: Data
        switch format {
        case .m3u8:
            data = Data(exportM3U8(name: name, tracks: tracks).utf8)
        case .json:
            data = try exportJSON(
                name: name,
                description: description,
                tracks: tracks,
                exportedAt: exportedAt
            )
        }

        try data.write(to: fileURL, options: [.atomic])
        return fileURL
    }

    /// Writes an exported file for a `Playlist` model into a temporary directory.
    public static func writeTemporaryFile(
        playlist: Playlist,
        tracks: [Track],
        format: PlaylistExportFormat,
        exportedAt: Date = Date(),
        baseDirectory: URL? = nil
    ) throws -> URL {
        try writeTemporaryFile(
            name: playlist.name,
            description: playlist.description,
            tracks: tracks,
            format: format,
            exportedAt: exportedAt,
            baseDirectory: baseDirectory
        )
    }

    /// Produces a cross-platform safe filename stem while preserving Unicode (e.g. CJK) characters.
    public static func sanitizedFilename(for rawName: String) -> String {
        let invalidScalars = CharacterSet(charactersIn: "/\\:*?\"<>|")
            .union(.controlCharacters)
            .union(.newlines)

        let replaced = rawName.unicodeScalars.map { scalar -> Character in
            invalidScalars.contains(scalar) ? "_" : Character(scalar)
        }
        var stem = String(replaced)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))

        if stem.isEmpty {
            stem = "playlist"
        }
        if stem.count > 80 {
            stem = String(stem.prefix(80))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        }
        return stem.isEmpty ? "playlist" : stem
    }

    /// Structured representation returned when parsing an imported `.json` or `.m3u8` playlist.
    public struct ImportedPlaylistDocument: Sendable, Equatable {
        public struct ImportedTrack: Sendable, Equatable {
            public let title: String
            public let artist: String
            public let album: String?
            public let duration: TimeInterval
            public let relativePath: String

            public init(
                title: String,
                artist: String,
                album: String? = nil,
                duration: TimeInterval = 0,
                relativePath: String
            ) {
                self.title = title
                self.artist = artist
                self.album = album
                self.duration = duration
                self.relativePath = relativePath
            }
        }

        public let name: String
        public let description: String?
        public let tracks: [ImportedTrack]

        public init(name: String, description: String? = nil, tracks: [ImportedTrack]) {
            self.name = name
            self.description = description
            self.tracks = tracks
        }
    }

    private struct TolerantJSONPlaylist: Decodable {
        struct TolerantTrack: Decodable {
            let title: String?
            let artist: String?
            let album: String?
            let duration: TimeInterval?
            let relativePath: String?
            let path: String?
        }

        let name: String?
        let description: String?
        let tracks: [TolerantTrack]
    }

    /// Parses an exported `.json` playlist document (or compatible minimal JSON with `tracks`).
    public static func parseJSON(
        _ data: Data,
        fallbackName: String = "匯入的播放清單"
    ) throws -> ImportedPlaylistDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(TolerantJSONPlaylist.self, from: data)
        let rawName = decoded.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = rawName.isEmpty ? fallbackName : rawName
        let rawDesc = decoded.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDesc = (rawDesc?.isEmpty == false) ? rawDesc : nil

        let tracks: [ImportedPlaylistDocument.ImportedTrack] = decoded.tracks.compactMap { entry in
            let path = (entry.relativePath ?? entry.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (entry.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = (entry.artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty || !title.isEmpty else { return nil }
            return ImportedPlaylistDocument.ImportedTrack(
                title: title,
                artist: artist,
                album: entry.album?.trimmingCharacters(in: .whitespacesAndNewlines),
                duration: max(0, entry.duration ?? 0),
                relativePath: path
            )
        }

        return ImportedPlaylistDocument(name: resolvedName, description: resolvedDesc, tracks: tracks)
    }

    /// Parses an extended UTF-8 `.m3u8` / `.m3u` playlist string.
    public static func parseM3U8(
        _ content: String,
        fallbackName: String = "匯入的播放清單"
    ) -> ImportedPlaylistDocument {
        var playlistName = fallbackName
        var tracks: [ImportedPlaylistDocument.ImportedTrack] = []
        var pendingTitle = ""
        var pendingArtist = ""
        var pendingDuration: TimeInterval = 0

        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("#PLAYLIST:") {
                let candidate = String(line.dropFirst("#PLAYLIST:".count)).trimmingCharacters(in: .whitespaces)
                if !candidate.isEmpty {
                    playlistName = candidate
                }
            } else if line.hasPrefix("#EXTINF:") {
                let payload = String(line.dropFirst("#EXTINF:".count))
                if let commaIndex = payload.firstIndex(of: ",") {
                    let durPart = payload[..<commaIndex].trimmingCharacters(in: .whitespaces)
                    pendingDuration = max(0, TimeInterval(durPart) ?? 0)
                    let display = payload[payload.index(after: commaIndex)...].trimmingCharacters(in: .whitespaces)
                    if let sepRange = display.range(of: " - ") {
                        pendingArtist = String(display[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                        pendingTitle = String(display[sepRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                    } else {
                        pendingArtist = ""
                        pendingTitle = display
                    }
                }
            } else if line.hasPrefix("#") {
                continue
            } else {
                tracks.append(
                    ImportedPlaylistDocument.ImportedTrack(
                        title: pendingTitle,
                        artist: pendingArtist,
                        album: nil,
                        duration: pendingDuration,
                        relativePath: line
                    )
                )
                pendingTitle = ""
                pendingArtist = ""
                pendingDuration = 0
            }
        }

        return ImportedPlaylistDocument(name: playlistName, description: nil, tracks: tracks)
    }

    /// Parses either `.json` or `.m3u8`/`.m3u` playlist data based on file extension (with JSON sniffing fallback).
    public static func parse(
        data: Data,
        fileExtension: String,
        fallbackName: String = "匯入的播放清單"
    ) throws -> ImportedPlaylistDocument {
        let ext = fileExtension.lowercased()
        if ext == "m3u8" || ext == "m3u" {
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            return parseM3U8(text, fallbackName: fallbackName)
        }
        if ext == "json" {
            return try parseJSON(data, fallbackName: fallbackName)
        }
        // For .txt or unknown extensions, detect JSON vs M3U8 cleanly.
        let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") {
            return try parseJSON(data, fallbackName: fallbackName)
        }
        return parseM3U8(trimmed, fallbackName: fallbackName)
    }

    private static func sanitizeSingleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}

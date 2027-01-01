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

    private static func sanitizeSingleLine(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}

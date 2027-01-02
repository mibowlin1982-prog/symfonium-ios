import Foundation

/// Represents a music track indexed from a remote server or cached locally.
public struct Track: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var serverID: UUID
    public var albumID: UUID?
    public var artistID: UUID?

    public var title: String
    public var artistName: String
    public var albumArtistName: String?
    public var albumTitle: String?
    public var genre: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var duration: TimeInterval

    /// Remote path relative to the server's `basePath`.
    public var filePath: String

    // MARK: - Incremental Sync Metadata
    public var fileSize: Int64
    public var remoteETag: String?
    public var modifiedAt: Date?

    // MARK: - Audio Quality Metadata
    public var audioFormat: String
    public var bitrate: Int?
    public var sampleRate: Int?
    public var bitDepth: Int?
    public var channels: Int?
    public var replayGainTrackDB: Double?
    public var replayGainAlbumDB: Double?

    // MARK: - Artwork & Lyrics
    public var artworkHash: String?
    public var hasEmbeddedLyrics: Bool
    public var sidecarLyricsPath: String?

    // MARK: - Library & Playback State
    public var isFavorite: Bool
    public var playCount: Int
    public var lastPlayedAt: Date?
    public var addedAt: Date

    // MARK: - CUE Sheet Virtual Track Metadata
    public var cueSheetPath: String?
    public var cueTrackNumber: Int?
    public var cueStartTime: TimeInterval?
    public var cueEndTime: TimeInterval?

    // MARK: - Offline Cache
    public var offlineCachedPath: String?
    public var isOfflineAvailable: Bool

    /// Returns `true` when this track represents a virtual sub-track sliced from a `.cue` sheet.
    public var isCueTrack: Bool {
        cueSheetPath != nil || cueStartTime != nil
    }

    /// Start offset (in seconds) within the underlying lossless image file.
    public var effectiveCueStartTime: TimeInterval {
        max(0, cueStartTime ?? 0)
    }

    /// End offset (in seconds) within the underlying image file, or `nil` to play until EOF.
    public var effectiveCueEndTime: TimeInterval? {
        guard let cueEndTime, cueEndTime > effectiveCueStartTime else { return nil }
        return cueEndTime
    }

    public init(
        id: UUID = UUID(),
        serverID: UUID,
        albumID: UUID? = nil,
        artistID: UUID? = nil,
        title: String,
        artistName: String,
        albumArtistName: String? = nil,
        albumTitle: String? = nil,
        genre: String? = nil,
        trackNumber: Int? = nil,
        discNumber: Int? = nil,
        year: Int? = nil,
        duration: TimeInterval = 0,
        filePath: String,
        fileSize: Int64 = 0,
        remoteETag: String? = nil,
        modifiedAt: Date? = nil,
        audioFormat: String = "FLAC",
        bitrate: Int? = nil,
        sampleRate: Int? = nil,
        bitDepth: Int? = nil,
        channels: Int? = nil,
        replayGainTrackDB: Double? = nil,
        replayGainAlbumDB: Double? = nil,
        artworkHash: String? = nil,
        hasEmbeddedLyrics: Bool = false,
        sidecarLyricsPath: String? = nil,
        isFavorite: Bool = false,
        playCount: Int = 0,
        lastPlayedAt: Date? = nil,
        addedAt: Date = Date(),
        cueSheetPath: String? = nil,
        cueTrackNumber: Int? = nil,
        cueStartTime: TimeInterval? = nil,
        cueEndTime: TimeInterval? = nil,
        offlineCachedPath: String? = nil,
        isOfflineAvailable: Bool = false
    ) {
        self.id = id
        self.serverID = serverID
        self.albumID = albumID
        self.artistID = artistID
        self.title = title
        self.artistName = artistName
        self.albumArtistName = albumArtistName
        self.albumTitle = albumTitle
        self.genre = genre
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.year = year
        self.duration = duration
        self.filePath = filePath
        self.fileSize = fileSize
        self.remoteETag = remoteETag
        self.modifiedAt = modifiedAt
        self.audioFormat = audioFormat
        self.bitrate = bitrate
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.replayGainTrackDB = replayGainTrackDB
        self.replayGainAlbumDB = replayGainAlbumDB
        self.artworkHash = artworkHash
        self.hasEmbeddedLyrics = hasEmbeddedLyrics
        self.sidecarLyricsPath = sidecarLyricsPath
        self.isFavorite = isFavorite
        self.playCount = playCount
        self.lastPlayedAt = lastPlayedAt
        self.addedAt = addedAt
        self.cueSheetPath = cueSheetPath
        self.cueTrackNumber = cueTrackNumber
        self.cueStartTime = cueStartTime
        self.cueEndTime = cueEndTime
        self.offlineCachedPath = offlineCachedPath
        self.isOfflineAvailable = isOfflineAvailable
    }

    /// Formats audio quality metadata for display (e.g., `FLAC • 24-bit / 96 kHz • 2840 kbps`).
    public var formattedQualityBadge: String {
        var parts: [String] = [audioFormat.uppercased()]
        if let bitDepth, let sampleRate {
            let kHz = Double(sampleRate) / 1000.0
            let kHzText = kHz.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0f kHz", kHz)
                : String(format: "%.1f kHz", kHz)
            parts.append("\(bitDepth)-bit / \(kHzText)")
        } else if let sampleRate {
            let kHz = Double(sampleRate) / 1000.0
            let kHzText = kHz.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0f kHz", kHz)
                : String(format: "%.1f kHz", kHz)
            parts.append(kHzText)
        }
        if let bitrate {
            parts.append("\(bitrate) kbps")
        }
        return parts.joined(separator: " • ")
    }
}

import Foundation

/// Represents an album aggregated from indexed tracks.
public struct Album: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var title: String
    public var albumArtist: String
    public var artistID: UUID?
    public var year: Int?
    public var genre: String?
    public var trackCount: Int
    public var totalDuration: TimeInterval
    public var artworkHash: String?
    public var addedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        albumArtist: String,
        artistID: UUID? = nil,
        year: Int? = nil,
        genre: String? = nil,
        trackCount: Int = 0,
        totalDuration: TimeInterval = 0,
        artworkHash: String? = nil,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.albumArtist = albumArtist
        self.artistID = artistID
        self.year = year
        self.genre = genre
        self.trackCount = trackCount
        self.totalDuration = totalDuration
        self.artworkHash = artworkHash
        self.addedAt = addedAt
    }
}

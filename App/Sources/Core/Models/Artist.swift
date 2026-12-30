import Foundation

/// Represents an album artist or track artist in the local library.
public struct Artist: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var name: String
    public var sortName: String?
    public var isAlbumArtist: Bool
    public var albumCount: Int
    public var trackCount: Int
    public var artworkHash: String?

    public init(
        id: UUID = UUID(),
        name: String,
        sortName: String? = nil,
        isAlbumArtist: Bool = true,
        albumCount: Int = 0,
        trackCount: Int = 0,
        artworkHash: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sortName = sortName
        self.isAlbumArtist = isAlbumArtist
        self.albumCount = albumCount
        self.trackCount = trackCount
        self.artworkHash = artworkHash
    }
}

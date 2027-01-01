import Foundation

/// Represents a user-curated playlist.
public struct Playlist: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var name: String
    public var description: String?
    public var trackCount: Int
    public var totalDuration: TimeInterval
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        trackCount: Int = 0,
        totalDuration: TimeInterval = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.trackCount = trackCount
        self.totalDuration = totalDuration
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Join entry associating a track with an ordered position inside a `Playlist`.
public struct PlaylistTrack: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var playlistID: UUID
    public var trackID: UUID
    public var position: Int
    public var addedAt: Date

    public init(
        id: UUID = UUID(),
        playlistID: UUID,
        trackID: UUID,
        position: Int,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.playlistID = playlistID
        self.trackID = trackID
        self.position = position
        self.addedAt = addedAt
    }
}

/// A playback history log entry for Recently Played and Most Played views.
public struct PlayHistoryEntry: Sendable, Identifiable, Codable, Hashable {
    public let id: UUID
    public var trackID: UUID
    public var playedAt: Date
    public var durationPlayed: TimeInterval
    public var completed: Bool

    public init(
        id: UUID = UUID(),
        trackID: UUID,
        playedAt: Date = Date(),
        durationPlayed: TimeInterval,
        completed: Bool
    ) {
        self.id = id
        self.trackID = trackID
        self.playedAt = playedAt
        self.durationPlayed = durationPlayed
        self.completed = completed
    }
}

/// Errors thrown by playlist persistence and export operations.
public enum PlaylistError: Error, Sendable, LocalizedError, Equatable {
    case emptyName
    case playlistNotFound(UUID)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "播放清單名稱不能為空"
        case .playlistNotFound:
            return "找不到指定的播放清單"
        }
    }
}

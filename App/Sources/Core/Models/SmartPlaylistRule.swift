import Foundation

/// Rule-based Smart Playlist definition backed by SQL queries.
public struct SmartPlaylistRule: Sendable, Identifiable, Codable, Hashable {
    public enum MatchMode: String, Sendable, Codable, CaseIterable, Hashable {
        case all
        case any
    }

    public enum Field: String, Sendable, Codable, CaseIterable, Hashable {
        case title
        case artist
        case albumArtist
        case album
        case genre
        case year
        case duration
        case bitDepth
        case sampleRate
        case bitrate
        case audioFormat
        case playCount
        case isFavorite
        case isOfflineAvailable
        case addedAt
        case lastPlayedAt
    }

    public enum Operator: String, Sendable, Codable, CaseIterable, Hashable {
        case equals
        case notEquals
        case contains
        case notContains
        case greaterThan
        case lessThan
        case inLastDays
        case isTrue
        case isFalse
    }

    public enum RuleValue: Sendable, Codable, Hashable {
        case string(String)
        case int(Int)
        case double(Double)
        case bool(Bool)
        case date(Date)
    }

    public struct Condition: Sendable, Identifiable, Codable, Hashable {
        public let id: UUID
        public var field: Field
        public var op: Operator
        public var value: RuleValue?

        public init(
            id: UUID = UUID(),
            field: Field,
            op: Operator,
            value: RuleValue? = nil
        ) {
            self.id = id
            self.field = field
            self.op = op
            self.value = value
        }
    }

    public enum SortField: String, Sendable, Codable, CaseIterable, Hashable {
        case title
        case artist
        case album
        case year
        case duration
        case playCount
        case addedAt
        case lastPlayedAt
        case random
    }

    public enum SortOrder: String, Sendable, Codable, CaseIterable, Hashable {
        case ascending
        case descending
    }

    public let id: UUID
    public var name: String
    public var matchMode: MatchMode
    public var conditions: [Condition]
    public var sortBy: SortField
    public var sortOrder: SortOrder
    public var limit: Int?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        matchMode: MatchMode = .all,
        conditions: [Condition] = [],
        sortBy: SortField = .addedAt,
        sortOrder: SortOrder = .descending,
        limit: Int? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.matchMode = matchMode
        self.conditions = conditions
        self.sortBy = sortBy
        self.sortOrder = sortOrder
        self.limit = limit
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

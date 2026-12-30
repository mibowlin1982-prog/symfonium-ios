import Foundation
import GRDB

/// Errors raised when translating a `SmartPlaylistRule` into a parameterized SQL query.
public enum SmartPlaylistQueryError: Error, Sendable, Equatable {
    case invalidConditionValue(field: SmartPlaylistRule.Field, op: SmartPlaylistRule.Operator)
    case incompatibleOperator(field: SmartPlaylistRule.Field, op: SmartPlaylistRule.Operator)
}

/// Parameterized GRDB SQL query generated from a `SmartPlaylistRule`.
public struct SmartPlaylistSQLQuery: Sendable {
    public let sql: String
    public let arguments: StatementArguments

    public init(sql: String, arguments: StatementArguments) {
        self.sql = sql
        self.arguments = arguments
    }
}

/// Translates `SmartPlaylistRule` predicates into parameterized GRDB SQL queries
/// against the `tracks` table, preventing SQL injection via strict column/operator
/// allowlists and bound `StatementArguments`.
public enum SmartPlaylistQueryBuilder {
    /// Builds a parameterized `SELECT tracks.* FROM tracks ...` query for `rule`.
    public static func buildQuery(
        for rule: SmartPlaylistRule,
        referenceDate: Date = Date()
    ) throws -> SmartPlaylistSQLQuery {
        var clauses: [String] = []
        var values: [any DatabaseValueConvertible] = []

        for condition in rule.conditions {
            let fragment = try buildConditionSQL(condition, referenceDate: referenceDate)
            clauses.append(fragment.sql)
            values.append(contentsOf: fragment.values)
        }

        var sql = "SELECT tracks.* FROM tracks"
        if !clauses.isEmpty {
            let joiner = rule.matchMode == .all ? " AND " : " OR "
            sql += " WHERE " + clauses.map { "(\($0))" }.joined(separator: joiner)
        }

        sql += " ORDER BY " + orderByClause(sortBy: rule.sortBy, sortOrder: rule.sortOrder)

        if let limit = rule.limit, limit > 0 {
            sql += " LIMIT ?"
            values.append(limit)
        }

        return SmartPlaylistSQLQuery(sql: sql, arguments: StatementArguments(values))
    }

    /// Executes `rule` against a GRDB `Database` connection and returns matching `Track`s.
    public static func fetchTracks(
        for rule: SmartPlaylistRule,
        in db: Database,
        referenceDate: Date = Date()
    ) throws -> [Track] {
        let query = try buildQuery(for: rule, referenceDate: referenceDate)
        return try Track.fetchAll(db, sql: query.sql, arguments: query.arguments)
    }

    // MARK: - Condition Translation

    private static func buildConditionSQL(
        _ condition: SmartPlaylistRule.Condition,
        referenceDate: Date
    ) throws -> (sql: String, values: [any DatabaseValueConvertible]) {
        let column = columnName(for: condition.field)

        switch condition.op {
        case .isTrue:
            guard isBooleanField(condition.field) else {
                throw SmartPlaylistQueryError.incompatibleOperator(field: condition.field, op: condition.op)
            }
            return ("\(column) = 1", [])

        case .isFalse:
            guard isBooleanField(condition.field) else {
                throw SmartPlaylistQueryError.incompatibleOperator(field: condition.field, op: condition.op)
            }
            return ("\(column) = 0", [])

        case .inLastDays:
            guard isDateField(condition.field) else {
                throw SmartPlaylistQueryError.incompatibleOperator(field: condition.field, op: condition.op)
            }
            guard case .int(let days) = condition.value, days >= 0 else {
                throw SmartPlaylistQueryError.invalidConditionValue(field: condition.field, op: condition.op)
            }
            let cutoff = referenceDate.addingTimeInterval(-Double(days) * 86_400)
            return ("\(column) >= ?", [cutoff])

        case .equals:
            let arg = try databaseValue(from: condition.value, field: condition.field, op: condition.op)
            if isStringField(condition.field) {
                return ("\(column) = ? COLLATE NOCASE", [arg])
            }
            return ("\(column) = ?", [arg])

        case .notEquals:
            let arg = try databaseValue(from: condition.value, field: condition.field, op: condition.op)
            if isStringField(condition.field) {
                return ("(\(column) IS NULL OR \(column) != ? COLLATE NOCASE)", [arg])
            }
            return ("(\(column) IS NULL OR \(column) != ?)", [arg])

        case .contains:
            guard isStringField(condition.field) else {
                throw SmartPlaylistQueryError.incompatibleOperator(field: condition.field, op: condition.op)
            }
            guard case .string(let text) = condition.value else {
                throw SmartPlaylistQueryError.invalidConditionValue(field: condition.field, op: condition.op)
            }
            let pattern = "%\(escapeLikePattern(text))%"
            return ("\(column) LIKE ? ESCAPE '\\'", [pattern])

        case .notContains:
            guard isStringField(condition.field) else {
                throw SmartPlaylistQueryError.incompatibleOperator(field: condition.field, op: condition.op)
            }
            guard case .string(let text) = condition.value else {
                throw SmartPlaylistQueryError.invalidConditionValue(field: condition.field, op: condition.op)
            }
            let pattern = "%\(escapeLikePattern(text))%"
            return ("(\(column) IS NULL OR \(column) NOT LIKE ? ESCAPE '\\')", [pattern])

        case .greaterThan:
            let arg = try databaseValue(from: condition.value, field: condition.field, op: condition.op)
            return ("\(column) > ?", [arg])

        case .lessThan:
            let arg = try databaseValue(from: condition.value, field: condition.field, op: condition.op)
            return ("\(column) < ?", [arg])
        }
    }

    private static func databaseValue(
        from value: SmartPlaylistRule.RuleValue?,
        field: SmartPlaylistRule.Field,
        op: SmartPlaylistRule.Operator
    ) throws -> any DatabaseValueConvertible {
        guard let value else {
            throw SmartPlaylistQueryError.invalidConditionValue(field: field, op: op)
        }
        switch value {
        case .string(let str):
            return str
        case .int(let intVal):
            return intVal
        case .double(let dblVal):
            return dblVal
        case .bool(let boolVal):
            return boolVal
        case .date(let dateVal):
            return dateVal
        }
    }

    private static func escapeLikePattern(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    // MARK: - Allowlisted Column & Sort Mappings

    private static func columnName(for field: SmartPlaylistRule.Field) -> String {
        switch field {
        case .title: return "tracks.title"
        case .artist: return "tracks.artist"
        case .albumArtist: return "tracks.album_artist"
        case .album: return "tracks.album"
        case .genre: return "tracks.genre"
        case .year: return "tracks.year"
        case .duration: return "tracks.duration"
        case .bitDepth: return "tracks.bit_depth"
        case .sampleRate: return "tracks.sample_rate"
        case .bitrate: return "tracks.bitrate"
        case .audioFormat: return "tracks.audio_format"
        case .playCount: return "tracks.play_count"
        case .isFavorite: return "tracks.is_favorite"
        case .isOfflineAvailable: return "tracks.is_offline_available"
        case .addedAt: return "tracks.added_at"
        case .lastPlayedAt: return "tracks.last_played_at"
        }
    }

    private static func isStringField(_ field: SmartPlaylistRule.Field) -> Bool {
        switch field {
        case .title, .artist, .albumArtist, .album, .genre, .audioFormat:
            return true
        case .year, .duration, .bitDepth, .sampleRate, .bitrate, .playCount,
             .isFavorite, .isOfflineAvailable, .addedAt, .lastPlayedAt:
            return false
        }
    }

    private static func isBooleanField(_ field: SmartPlaylistRule.Field) -> Bool {
        field == .isFavorite || field == .isOfflineAvailable
    }

    private static func isDateField(_ field: SmartPlaylistRule.Field) -> Bool {
        field == .addedAt || field == .lastPlayedAt
    }

    private static func orderByClause(
        sortBy: SmartPlaylistRule.SortField,
        sortOrder: SmartPlaylistRule.SortOrder
    ) -> String {
        if sortBy == .random {
            return "RANDOM()"
        }
        let direction = sortOrder == .ascending ? "ASC" : "DESC"
        let column: String
        switch sortBy {
        case .title: column = "tracks.title"
        case .artist: column = "tracks.artist"
        case .album: column = "tracks.album"
        case .year: column = "tracks.year"
        case .duration: column = "tracks.duration"
        case .playCount: column = "tracks.play_count"
        case .addedAt: column = "tracks.added_at"
        case .lastPlayedAt: column = "tracks.last_played_at"
        case .random: column = "RANDOM()"
        }
        return "\(column) \(direction)"
    }
}

public extension AppDatabase {
    /// Evaluates a `SmartPlaylistRule` using `SmartPlaylistQueryBuilder` and returns matching tracks.
    func fetchTracks(
        for smartPlaylist: SmartPlaylistRule,
        referenceDate: Date = Date()
    ) async throws -> [Track] {
        try await dbWriter.read { db in
            try SmartPlaylistQueryBuilder.fetchTracks(
                for: smartPlaylist,
                in: db,
                referenceDate: referenceDate
            )
        }
    }
}

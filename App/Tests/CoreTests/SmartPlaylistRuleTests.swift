import XCTest
@testable import Core

final class SmartPlaylistRuleTests: XCTestCase {
    func testSmartPlaylistRuleSerializationRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let rule = SmartPlaylistRule(
            name: "Hi-Res Favorites",
            matchMode: .all,
            conditions: [
                .init(field: .bitDepth, op: .greaterThan, value: .int(16)),
                .init(field: .isFavorite, op: .isTrue, value: .bool(true)),
                .init(field: .genre, op: .contains, value: .string("Jazz")),
                .init(field: .addedAt, op: .inLastDays, value: .int(30)),
                .init(field: .duration, op: .lessThan, value: .double(600.5)),
                .init(field: .lastPlayedAt, op: .greaterThan, value: .date(now))
            ],
            sortBy: .playCount,
            sortOrder: .descending,
            limit: 50,
            createdAt: now,
            updatedAt: now
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(rule)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(SmartPlaylistRule.self, from: data)

        XCTAssertEqual(decoded, rule)
        XCTAssertEqual(decoded.conditions.count, 6)
        XCTAssertEqual(decoded.matchMode, .all)
        XCTAssertEqual(decoded.limit, 50)
    }
}

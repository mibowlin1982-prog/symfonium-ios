import XCTest
@testable import Core

final class PerHostTLSTrustPolicyTests: XCTestCase {
    func testNormalizeSHA256AcceptsColonsAndUppercase() {
        let raw = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"
        let normalized = PerHostTLSTrustPolicy.normalizeSHA256(raw)
        XCTAssertEqual(
            normalized,
            "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899"
        )
    }

    func testNormalizeSHA256RejectsInvalidInput() {
        XCTAssertNil(PerHostTLSTrustPolicy.normalizeSHA256("short"))
        XCTAssertNil(PerHostTLSTrustPolicy.normalizeSHA256(String(repeating: "z", count: 64)))
    }

    func testNormalizeHostKey() {
        let key = PerHostTLSTrustPolicy.normalizeHostKey(host: "  DS223.LOCAL ", port: 5006)
        XCTAssertEqual(key, "pin:ds223.local:5006")
    }
}

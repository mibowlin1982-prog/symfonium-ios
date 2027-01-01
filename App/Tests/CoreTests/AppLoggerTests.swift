import Foundation
import XCTest
@testable import Core

final class AppLoggerTests: XCTestCase {
    func testAppLoggerPersistsFiltersSanitizesAndExportsTXT() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppLoggerTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logger = AppLogger(directory: tempDir)
        logger.log(level: .info, category: "Test", message: "Started playback", synchronous: true)
        logger.log(
            level: .error,
            category: "WebDAV",
            message: "Request failed Authorization: Basic dXNlcjpzZWNyZXQ=",
            synchronous: true
        )
        logger.log(level: .warning, category: "Scanner", message: "Skipped unreadable file", synchronous: true)

        let allLines = logger.recentLines(errorsOnly: false)
        XCTAssertEqual(allLines.count, 3)

        let errorLines = logger.recentLines(errorsOnly: true)
        XCTAssertEqual(errorLines.count, 2)
        XCTAssertTrue(errorLines[0].contains("[REDACTED]"))
        XCTAssertFalse(errorLines[0].contains("dXNlcjpzZWNyZXQ="))

        let exportURL = try XCTUnwrap(logger.exportReportFileURL(contextSummary: "Servers configured: 1"))
        defer { try? FileManager.default.removeItem(at: exportURL) }
        XCTAssertEqual(exportURL.pathExtension, "txt")

        let exportedText = try String(contentsOf: exportURL, encoding: .utf8)
        XCTAssertTrue(exportedText.contains("Olein Player Diagnostic Report"))
        XCTAssertTrue(exportedText.contains("Servers configured: 1"))
        XCTAssertTrue(exportedText.contains("Started playback"))
        XCTAssertTrue(exportedText.contains("[REDACTED]"))

        logger.clearLogs()
        XCTAssertEqual(logger.recentLines(errorsOnly: true).count, 0)
    }
}

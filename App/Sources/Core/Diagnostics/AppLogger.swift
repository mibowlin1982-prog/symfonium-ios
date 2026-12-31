import Foundation
import os
#if canImport(Darwin)
import Darwin
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Log severity levels persisted by `AppLogger`.
public enum AppLogLevel: String, Sendable, CaseIterable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
    case crash = "CRASH"
}

/// Thread-safe persistent diagnostic & crash logger for Olien Player.
///
/// Writes structured entries to `Application Support/OlienPlayer/Logs/olien-diagnostic.log`
/// with automatic rotation (2 MB max + `.prev` backup), keeps an in-memory tail for UI preview,
/// captures uncaught Objective-C exceptions & fatal POSIX signals, and exports sanitized `.txt` reports.
public final class AppLogger: @unchecked Sendable {
    public static let shared = AppLogger()

    public let logDirectory: URL
    public let currentLogURL: URL
    public let previousLogURL: URL

    private let maxLogBytes: Int64 = 2 * 1024 * 1024 // 2 MB
    private let maxInMemoryLines = 400
    private let writeQueue = DispatchQueue(label: "com.olien.player.logger", qos: .utility)
    private let stateLock = OSAllocatedUnfairLock(initialState: LoggerState())
    private let osLogger = Logger(subsystem: "com.olien.player", category: "Diagnostics")

    private struct LoggerState {
        var recentLines: [String] = []
        var crashHandlersInstalled = false
    }

    // Stored statically so POSIX signal handlers can write directly to disk.
    nonisolated(unsafe) private static var crashFileDescriptor: Int32 = -1
    nonisolated(unsafe) private static var previousExceptionHandler: NSUncaughtExceptionHandler?

    private static func currentTimestampString() -> String {
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return Date().formatted(style)
    }

    public init(directory: URL? = nil) {
        let fm = FileManager.default
        let resolvedDir: URL
        if let directory {
            resolvedDir = directory
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
            resolvedDir = appSupport
                .appendingPathComponent("OlienPlayer", isDirectory: true)
                .appendingPathComponent("Logs", isDirectory: true)
        }
        try? fm.createDirectory(at: resolvedDir, withIntermediateDirectories: true)

        self.logDirectory = resolvedDir
        self.currentLogURL = resolvedDir.appendingPathComponent("olien-diagnostic.log", isDirectory: false)
        self.previousLogURL = resolvedDir.appendingPathComponent("olien-diagnostic.prev.log", isDirectory: false)

        preloadRecentLines()
    }

    // MARK: - Logging API

    public func info(_ category: String, _ message: String) {
        log(level: .info, category: category, message: message)
    }

    public func warning(_ category: String, _ message: String) {
        log(level: .warning, category: category, message: message)
    }

    public func error(_ category: String, _ message: String) {
        log(level: .error, category: category, message: message)
    }

    public func crash(_ category: String, _ message: String) {
        log(level: .crash, category: category, message: message, synchronous: true)
    }

    /// Writes an info breadcrumb synchronously to disk so steps immediately preceding a crash are preserved.
    public func step(_ category: String, _ message: String) {
        log(level: .info, category: category, message: message, synchronous: true)
    }

    public func log(
        level: AppLogLevel,
        category: String,
        message: String,
        synchronous: Bool = false
    ) {
        let sanitized = Self.sanitize(message)
        let timestamp = Self.currentTimestampString()
        let line = "[\(timestamp)] [\(level.rawValue)] [\(category)] \(sanitized)"

        switch level {
        case .info:
            osLogger.info("\(category, privacy: .public): \(sanitized, privacy: .public)")
        case .warning:
            osLogger.warning("\(category, privacy: .public): \(sanitized, privacy: .public)")
        case .error:
            osLogger.error("\(category, privacy: .public): \(sanitized, privacy: .public)")
        case .crash:
            osLogger.fault("\(category, privacy: .public): \(sanitized, privacy: .public)")
        }

        let maxMem = maxInMemoryLines
        stateLock.withLock { state in
            state.recentLines.append(line)
            if state.recentLines.count > maxMem {
                state.recentLines.removeFirst(state.recentLines.count - maxMem)
            }
        }

        let writeBlock: @Sendable () -> Void = { [self] in
            self.appendLineToDisk(line + "\n")
        }
        if synchronous {
            writeQueue.sync(execute: writeBlock)
        } else {
            writeQueue.async(execute: writeBlock)
        }
    }

    // MARK: - Crash & Exception Handlers

    /// Installs uncaught `NSException` and fatal POSIX signal handlers to capture crashes across launches.
    public func installCrashHandlers() {
        let alreadyInstalled = stateLock.withLock { state -> Bool in
            if state.crashHandlersInstalled { return true }
            state.crashHandlersInstalled = true
            return false
        }
        guard !alreadyInstalled else { return }

        // Open log fd for crash markers.
        let path = currentLogURL.path
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            Self.crashFileDescriptor = fd
        }

        Self.previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n  ")
            let detail = "NSException \(exception.name.rawValue): \(exception.reason ?? "(no reason)")\n  \(stack)"
            AppLogger.shared.crash("UncaughtException", detail)
            AppLogger.previousExceptionHandler?(exception)
        }

        let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP]
        for sig in signals {
            signal(sig) { signalNumber in
                let fd = AppLogger.crashFileDescriptor
                if fd >= 0 {
                    let msg: StaticString
                    switch signalNumber {
                    case SIGABRT:
                        msg = "\n[CRASH] [Signal] Caught SIGABRT (6) — app aborted unexpectedly.\n"
                    case SIGSEGV:
                        msg = "\n[CRASH] [Signal] Caught SIGSEGV (11) — invalid memory access.\n"
                    case SIGBUS:
                        msg = "\n[CRASH] [Signal] Caught SIGBUS (10) — bus error.\n"
                    case SIGILL:
                        msg = "\n[CRASH] [Signal] Caught SIGILL (4) — illegal instruction.\n"
                    case SIGTRAP:
                        msg = "\n[CRASH] [Signal] Caught SIGTRAP (5) — fatal trap/assertion.\n"
                    default:
                        msg = "\n[CRASH] [Signal] Caught fatal signal.\n"
                    }
                    msg.withUTF8Buffer { ptr in
                        if let base = ptr.baseAddress {
                            _ = write(fd, base, ptr.count)
                        }
                    }
                    let nl: StaticString = "\n"
                    for symbol in Thread.callStackSymbols.prefix(24) {
                        symbol.utf8CString.withUnsafeBufferPointer { cbuf in
                            if let base = cbuf.baseAddress, cbuf.count > 1 {
                                _ = write(fd, base, cbuf.count - 1)
                            }
                        }
                        nl.withUTF8Buffer { ptr in
                            if let base = ptr.baseAddress {
                                _ = write(fd, base, ptr.count)
                            }
                        }
                    }
                    fsync(fd)
                }
                signal(signalNumber, SIG_DFL)
                raise(signalNumber)
            }
        }

        info("AppLogger", "Diagnostic logger & crash handlers installed.")
    }

    // MARK: - Reading & Exporting

    /// Returns the latest in-memory log lines (oldest first).
    public func recentLines(errorsOnly: Bool = false) -> [String] {
        stateLock.withLock { state in
            if errorsOnly {
                return state.recentLines.filter { $0.contains("[ERROR]") || $0.contains("[CRASH]") || $0.contains("[WARN]") }
            }
            return state.recentLines
        }
    }

    /// Reads the combined persistent log text (previous rotation + current log).
    public func readAllLogText() -> String {
        writeQueue.sync {
            var parts: [String] = []
            if let prev = try? String(contentsOf: previousLogURL, encoding: .utf8), !prev.isEmpty {
                parts.append("=== Previous Log ===\n" + prev)
            }
            if let curr = try? String(contentsOf: currentLogURL, encoding: .utf8), !curr.isEmpty {
                parts.append(curr)
            }
            if parts.isEmpty {
                return stateLock.withLock { $0.recentLines.joined(separator: "\n") }
            }
            return parts.joined(separator: "\n")
        }
    }

    /// Generates a formatted `.txt` report file in `temporaryDirectory` ready for sharing.
    public func exportReportFileURL(contextSummary: String? = nil) -> URL? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "OlienPlayer-Log-\(formatter.string(from: Date())).txt"
        let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)

        var headerLines: [String] = [
            "Olien Player Diagnostic Report",
            "Generated: \(Self.currentTimestampString())"
        ]

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        headerLines.append("App Version: \(appVersion) (\(buildNumber))")

        #if canImport(UIKit)
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let machine = Self.deviceModelIdentifier()
        headerLines.append("Device: \(machine) / iOS \(osVersion)")
        #else
        headerLines.append("OS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        #endif

        if let contextSummary, !contextSummary.isEmpty {
            headerLines.append("")
            headerLines.append("--- Environment Summary ---")
            headerLines.append(contextSummary)
        }

        headerLines.append("")
        headerLines.append("--- Diagnostic Logs ---")
        let body = readAllLogText()
        let content = headerLines.joined(separator: "\n") + "\n" + (body.isEmpty ? "(No log entries recorded yet.)\n" : body)

        do {
            try content.write(to: exportURL, atomically: true, encoding: .utf8)
            return exportURL
        } catch {
            return nil
        }
    }

    /// Removes persisted and in-memory log entries.
    public func clearLogs() {
        stateLock.withLock { $0.recentLines.removeAll() }
        writeQueue.sync {
            let fm = FileManager.default
            try? fm.removeItem(at: previousLogURL)
            try? "".write(to: currentLogURL, atomically: true, encoding: .utf8)
        }
        info("AppLogger", "Logs cleared by user.")
    }

    /// Returns total disk size in bytes used by persisted logs.
    public func totalLogBytes() -> Int64 {
        writeQueue.sync {
            let fm = FileManager.default
            let curr = ((try? fm.attributesOfItem(atPath: currentLogURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let prev = ((try? fm.attributesOfItem(atPath: previousLogURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            return curr + prev
        }
    }

    // MARK: - Internal Helpers

    private func preloadRecentLines() {
        guard let text = try? String(contentsOf: currentLogURL, encoding: .utf8), !text.isEmpty else {
            return
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let tail = Array(lines.suffix(maxInMemoryLines))
        stateLock.withLock { $0.recentLines = tail }
    }

    private func appendLineToDisk(_ lineWithNewline: String) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: logDirectory.path) {
            try? fm.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        }
        if let attrs = try? fm.attributesOfItem(atPath: currentLogURL.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size >= maxLogBytes {
            try? fm.removeItem(at: previousLogURL)
            try? fm.moveItem(at: currentLogURL, to: previousLogURL)
            if Self.crashFileDescriptor >= 0 {
                close(Self.crashFileDescriptor)
                Self.crashFileDescriptor = open(currentLogURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
            }
        }

        let data = Data(lineWithNewline.utf8)
        if !fm.fileExists(atPath: currentLogURL.path) {
            fm.createFile(atPath: currentLogURL.path, contents: data)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: currentLogURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    /// Strips accidental Authorization headers from logged strings for safety.
    private static func sanitize(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: " ")
        if text.lowercased().contains("authorization: basic ") {
            if let range = text.range(of: "authorization: basic ", options: .caseInsensitive) {
                text = String(text[..<range.upperBound]) + "[REDACTED]"
            }
        }
        return text
    }

    private static func deviceModelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 1) { cStr in
                String(cString: cStr)
            }
        }
    }
}

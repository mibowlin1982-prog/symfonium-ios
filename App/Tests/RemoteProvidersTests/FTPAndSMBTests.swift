import Core
import Foundation
import XCTest
@testable import RemoteProviders

private struct InMemoryCredentialStore: ServerCredentialStoring {
    func loadCredentials(forServerID serverID: UUID) throws -> ServerCredentials? { nil }
}

final class FTPAndSMBTests: XCTestCase {

    // MARK: - FTP MLSD Parsing

    func testFTPMLSDParsingWithCJKAndSynologyIgnores() {
        let mlsd = """
        type=cdir;modify=20250315120000; .
        type=pdir;modify=20250315120000; ..
        type=dir;modify=20250315120000;UNIX.mode=0755; @eaDir
        type=dir;modify=20250315120000;UNIX.mode=0755; #recycle
        type=dir;modify=20250315120000;UNIX.mode=0755; 宇多田ヒカル
        type=file;size=42105600;modify=20250315143022;UNIX.mode=0644; 周杰倫 - 七里香 (24-bit).flac
        type=file;size=4096;modify=20250315143022; ._周杰倫 - 七里香 (24-bit).flac
        """

        let entries = FTPListingParser.parseMLSDResponse(
            mlsd,
            basePath: "/music",
            ignoredPatterns: ServerProfile.defaultSynologyIgnoredPatterns
        )

        XCTAssertEqual(entries.count, 2)

        let dir = entries[0]
        XCTAssertEqual(dir.name, "宇多田ヒカル")
        XCTAssertEqual(dir.path, "/music/宇多田ヒカル")
        XCTAssertTrue(dir.isDirectory)
        XCTAssertNil(dir.size)

        let file = entries[1]
        XCTAssertEqual(file.name, "周杰倫 - 七里香 (24-bit).flac")
        XCTAssertEqual(file.path, "/music/周杰倫 - 七里香 (24-bit).flac")
        XCTAssertFalse(file.isDirectory)
        XCTAssertEqual(file.size, 42_105_600)
        XCTAssertNotNil(file.modifiedAt)
    }

    // MARK: - FTP Unix LIST Parsing

    func testFTPUnixListParsingWithCJKAndSymlinks() {
        let list = """
        total 128
        drwxr-xr-x   2 admin users      4096 Mar 15 14:30 .
        drwxr-xr-x   5 admin users      4096 Mar 15 14:30 ..
        drwxr-xr-x   2 admin users      4096 Mar 15 14:30 @eaDir
        drwxr-xr-x   4 admin users      4096 Mar 15  2025 日本語アルバム
        -rw-r--r--   1 admin users  34567890 Mar 15 14:30 周杰倫 - 稻香.flac
        lrwxrwxrwx   1 root  root         18 Jan  1  2025 最新精選 -> /volume1/music/best
        """

        let entries = FTPListingParser.parseUnixListResponse(
            list,
            basePath: "/music",
            ignoredPatterns: ServerProfile.defaultSynologyIgnoredPatterns
        )

        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].name, "日本語アルバム")
        XCTAssertTrue(entries[0].isDirectory)

        XCTAssertEqual(entries[1].name, "周杰倫 - 稻香.flac")
        XCTAssertFalse(entries[1].isDirectory)
        XCTAssertEqual(entries[1].size, 34_567_890)

        XCTAssertEqual(entries[2].name, "最新精選")
        XCTAssertFalse(entries[2].isDirectory)
    }

    // MARK: - PASV / EPSV Parsing

    func testPASVAndEPSVParsingMatchesSynologyPassiveRange() {
        let pasv = FTPListingParser.parsePASVResponse("227 Entering Passive Mode (192,168,1,50,216,240).")
        XCTAssertEqual(pasv?.host, "192.168.1.50")
        XCTAssertEqual(pasv?.port, 55536)
        XCTAssertTrue(FTPListingParser.synologyDefaultPassivePortRange.contains(55536))

        let epsv = FTPListingParser.parseEPSVResponse("229 Entering Extended Passive Mode (|||55567|)")
        XCTAssertEqual(epsv, 55567)
        XCTAssertTrue(FTPListingParser.synologyDefaultPassivePortRange.contains(55567))
    }

    // MARK: - Synology Guest Login Rejection

    func testFTPRejectsEmptyAndGuestLoginsOnSynologyPreset() async throws {
        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.2,
            retryBackoffSeconds: 0.0,
            tcpProbe: { _, _, _ in true },
            sleepHandler: { _ in }
        )

        for invalidUser in [nil, "", "   ", "guest", "GUEST", "anonymous"] {
            let profile = ServerProfile.synologyDS223Preset(
                protocolType: .ftp,
                primaryLANHost: "192.168.1.50",
                username: invalidUser
            )
            let provider = FTPProvider(
                profile: profile,
                endpointResolver: resolver,
                keychainStore: InMemoryCredentialStore(),
                sessionFactory: { MockFTPSession(files: [:]) }
            )

            do {
                _ = try await provider.testConnection()
                XCTFail("Expected authenticationFailed for username '\(invalidUser ?? "nil")'")
            } catch let error as RemoteProviderError {
                guard case .authenticationFailed = error else {
                    XCTFail("Unexpected error: \(error)")
                    return
                }
            }
        }
    }

    // MARK: - FTP Connection Limit Enforcement (<= 2)

    func testFTPConnectionLimitCapsAtTwoConcurrentConnections() async throws {
        let tracker = ConcurrencyTracker()
        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.2,
            retryBackoffSeconds: 0.0,
            tcpProbe: { _, _, _ in true },
            sleepHandler: { _ in }
        )

        // Even if profile requests 4 connections, ServerProfile & FTPProvider clamp FTP to <= 2.
        let profile = ServerProfile(
            name: "Synology DS223",
            protocolType: .ftp,
            primaryHost: "192.168.1.50",
            useTLS: false,
            username: "audio_user",
            maxConcurrentConnections: 4
        )
        let sampleData = Data(repeating: 0xAB, count: 1024)
        let provider = FTPProvider(
            profile: profile,
            endpointResolver: resolver,
            keychainStore: InMemoryCredentialStore(),
            sessionFactory: {
                MockFTPSession(
                    files: ["/music/test.flac": sampleData],
                    tracker: tracker,
                    readDelayNanoseconds: 30_000_000
                )
            }
        )

        XCTAssertEqual(provider.effectiveMaxConnections, 2)

        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await provider.readRange(path: "/music/test.flac", offset: 0, length: 64)
                }
            }
            for try await chunk in group {
                XCTAssertEqual(chunk.count, 64)
            }
        }

        let maxObserved = await tracker.maxObserved
        XCTAssertLessThanOrEqual(maxObserved, 2)
        XCTAssertGreaterThanOrEqual(maxObserved, 1)
    }

    // MARK: - FTP readRange Boundary Clamping & MLSD -> LIST Fallback

    func testFTPReadRangeBoundaryClamping() async throws {
        let payload = Data("0123456789ABCDEF".utf8) // 16 bytes
        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.2,
            retryBackoffSeconds: 0.0,
            tcpProbe: { _, _, _ in true },
            sleepHandler: { _ in }
        )
        let profile = ServerProfile.synologyDS223Preset(
            protocolType: .ftp,
            primaryLANHost: "192.168.1.50",
            useTLS: false,
            username: "audio_user"
        )
        let provider = FTPProvider(
            profile: profile,
            endpointResolver: resolver,
            keychainStore: InMemoryCredentialStore(),
            sessionFactory: {
                MockFTPSession(files: ["/music/sample.flac": payload])
            }
        )

        // Normal middle range
        let mid = try await provider.readRange(path: "/music/sample.flac", offset: 4, length: 4)
        XCTAssertEqual(String(data: mid, encoding: .utf8), "4567")

        // Clamped past EOF
        let clamped = try await provider.readRange(path: "/music/sample.flac", offset: 12, length: 100)
        XCTAssertEqual(String(data: clamped, encoding: .utf8), "CDEF")

        // Offset >= file size -> empty Data
        let pastEOF = try await provider.readRange(path: "/music/sample.flac", offset: 16, length: 10)
        XCTAssertTrue(pastEOF.isEmpty)

        // Zero length -> empty Data
        let zero = try await provider.readRange(path: "/music/sample.flac", offset: 0, length: 0)
        XCTAssertTrue(zero.isEmpty)

        // Negative offset -> invalidRange
        do {
            _ = try await provider.readRange(path: "/music/sample.flac", offset: -1, length: 10)
            XCTFail("Expected invalidRange")
        } catch let error as RemoteProviderError {
            XCTAssertEqual(error, .invalidRange(offset: -1, length: 10))
        }
    }

    func testFTPListDirectoryFallsBackToUnixListWhenMLSDUnsupported() async throws {
        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.2,
            retryBackoffSeconds: 0.0,
            tcpProbe: { _, _, _ in true },
            sleepHandler: { _ in }
        )
        let profile = ServerProfile.synologyDS223Preset(
            protocolType: .ftp,
            primaryLANHost: "192.168.1.50",
            useTLS: false,
            username: "audio_user"
        )
        let provider = FTPProvider(
            profile: profile,
            endpointResolver: resolver,
            keychainStore: InMemoryCredentialStore(),
            sessionFactory: {
                MockFTPSession(
                    files: [:],
                    supportsMLSD: false,
                    unixListOutput: """
                    total 16
                    -rw-r--r-- 1 admin users 2048 Mar 15 14:30 夜に駆ける.flac
                    drwxr-xr-x 2 admin users 4096 Mar 15 14:30 @eaDir
                    """
                )
            }
        )

        let entries = try await provider.listDirectory(path: "/music")
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].name, "夜に駆ける.flac")
        XCTAssertEqual(entries[0].path, "/music/夜に駆ける.flac")
    }

    // MARK: - SMBProvider Share Resolution, Filtering & readRange Clamping

    func testSMBShareSplittingAndReadRangeBoundaryClamping() async throws {
        let split1 = SMBProvider.splitShareAndRelativePath(
            requestedPath: "/music/周杰倫/稻香.flac",
            defaultBasePath: "/music"
        )
        XCTAssertEqual(split1.share, "music")
        XCTAssertEqual(split1.relativePath, "周杰倫/稻香.flac")

        let split2 = SMBProvider.splitShareAndRelativePath(
            requestedPath: "/",
            defaultBasePath: "/music"
        )
        XCTAssertEqual(split2.share, "music")
        XCTAssertEqual(split2.relativePath, "")

        let fileBytes = Data("ABCDEFGHIJKLMNOP".utf8) // 16 bytes
        let resolver = EndpointResolver(
            lanProbeTimeoutSeconds: 0.2,
            retryBackoffSeconds: 0.0,
            tcpProbe: { host, _, _ in host == "nas.local" },
            sleepHandler: { _ in }
        )
        let profile = ServerProfile.synologyDS223Preset(
            protocolType: .smb,
            primaryLANHost: "nas.local",
            fallbackDDNSHost: "nas.example.com",
            basePath: "/music",
            username: "audio_user"
        )

        let mockSession = MockSMBSession(
            shares: ["music", "@eaDir", "homes"],
            entriesByPath: [
                "": [
                    RemoteFileEntry(name: "@eaDir", path: "@eaDir", isDirectory: true),
                    RemoteFileEntry(name: "稻香.flac", path: "稻香.flac", isDirectory: false, size: 16)
                ]
            ],
            filesByPath: ["稻香.flac": fileBytes]
        )

        let smb = SMBProvider(
            profile: profile,
            endpointResolver: resolver,
            keychainStore: InMemoryCredentialStore(),
            sessionFactory: { _, _, _ in mockSession }
        )

        let shares = try await smb.listShares()
        XCTAssertEqual(shares, ["music", "homes"])

        let listing = try await smb.listDirectory(path: "/music")
        XCTAssertEqual(listing.count, 1)
        XCTAssertEqual(listing[0].name, "稻香.flac")
        XCTAssertEqual(listing[0].path, "/music/稻香.flac")

        // Clamped past EOF
        let clamped = try await smb.readRange(path: "/music/稻香.flac", offset: 10, length: 50)
        XCTAssertEqual(String(data: clamped, encoding: .utf8), "KLMNOP")

        // Offset >= size -> empty
        let eof = try await smb.readRange(path: "/music/稻香.flac", offset: 16, length: 8)
        XCTAssertTrue(eof.isEmpty)

        // Length == 0 -> empty
        let zero = try await smb.readRange(path: "/music/稻香.flac", offset: 0, length: 0)
        XCTAssertTrue(zero.isEmpty)

        // Negative length -> invalidRange
        do {
            _ = try await smb.readRange(path: "/music/稻香.flac", offset: 0, length: -5)
            XCTFail("Expected invalidRange")
        } catch let error as RemoteProviderError {
            XCTAssertEqual(error, .invalidRange(offset: 0, length: -5))
        }
    }
}

// MARK: - Test Doubles

private actor ConcurrencyTracker {
    private var current = 0
    private(set) var maxObserved = 0

    func enter() {
        current += 1
        if current > maxObserved {
            maxObserved = current
        }
    }

    func exit() {
        current = max(0, current - 1)
    }
}

private final class MockDataBox: @unchecked Sendable {
    var data = Data()
}

private final class MockFTPDataChannel: FTPDataChannel, @unchecked Sendable {
    private let box: MockDataBox
    private var offset = 0

    init(box: MockDataBox) {
        self.box = box
    }

    func readChunk(maxLength: Int) async throws -> Data? {
        let data = box.data
        guard offset < data.count else { return nil }
        let end = min(data.count, offset + maxLength)
        let chunk = data.subdata(in: offset..<end)
        offset = end
        return chunk
    }

    func readAll(maxBytes: Int?) async throws -> Data {
        let data = box.data
        guard offset < data.count else { return Data() }
        let limit = maxBytes ?? (data.count - offset)
        let end = min(data.count, offset + limit)
        let result = data.subdata(in: offset..<end)
        offset = end
        return result
    }

    func close() async {}
}

private actor MockFTPSession: FTPClientSession {
    private let files: [String: Data]
    private let supportsMLSD: Bool
    private let unixListOutput: String
    private let tracker: ConcurrencyTracker?
    private let readDelayNanoseconds: UInt64

    private var pendingOffset: Int64 = 0
    private var nextDataBox = MockDataBox()
    private var entered = false

    init(
        files: [String: Data],
        supportsMLSD: Bool = true,
        unixListOutput: String = "",
        tracker: ConcurrencyTracker? = nil,
        readDelayNanoseconds: UInt64 = 0
    ) {
        self.files = files
        self.supportsMLSD = supportsMLSD
        self.unixListOutput = unixListOutput
        self.tracker = tracker
        self.readDelayNanoseconds = readDelayNanoseconds
    }

    func connect(host: String, port: Int, useTLS: Bool, timeout: TimeInterval) async throws -> FTPReply {
        if let tracker, !entered {
            entered = true
            await tracker.enter()
        }
        return FTPReply(code: 220, message: "220 Synology FTP ready")
    }

    func sendCommand(_ command: String, timeout: TimeInterval) async throws -> FTPReply {
        if command.hasPrefix("USER ") {
            return FTPReply(code: 331, message: "331 Password required")
        }
        if command.hasPrefix("PASS ") {
            return FTPReply(code: 230, message: "230 User logged in")
        }
        if command == "OPTS UTF8 ON" || command == "TYPE I" {
            return FTPReply(code: 200, message: "200 OK")
        }
        if command == "FEAT" {
            return FTPReply(code: 211, message: "211-Features:\n REST STREAM\n UTF8\n211 End")
        }
        if command == "EPSV" {
            return FTPReply(code: 229, message: "229 Entering Extended Passive Mode (|||55536|)")
        }
        if command.hasPrefix("SIZE ") {
            let path = String(command.dropFirst(5))
            if let data = files[path] {
                return FTPReply(code: 213, message: "213 \(data.count)")
            }
            return FTPReply(code: 550, message: "550 File not found")
        }
        if command.hasPrefix("REST ") {
            pendingOffset = Int64(command.dropFirst(5)) ?? 0
            return FTPReply(code: 350, message: "350 Restarting at \(pendingOffset)")
        }
        if command.hasPrefix("RETR ") {
            if readDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: readDelayNanoseconds)
            }
            let path = String(command.dropFirst(5))
            guard let data = files[path] else {
                return FTPReply(code: 550, message: "550 File not found")
            }
            let start = min(Int(pendingOffset), data.count)
            nextDataBox.data = data.subdata(in: start..<data.count)
            pendingOffset = 0
            return FTPReply(code: 150, message: "150 Opening BINARY mode data connection")
        }
        if command.hasPrefix("MLSD ") {
            if !supportsMLSD {
                return FTPReply(code: 502, message: "502 MLSD not implemented")
            }
            nextDataBox.data = Data()
            return FTPReply(code: 150, message: "150 Opening MLSD")
        }
        if command.hasPrefix("LIST ") {
            nextDataBox.data = Data(unixListOutput.utf8)
            return FTPReply(code: 150, message: "150 Opening LIST")
        }
        return FTPReply(code: 200, message: "200 OK")
    }

    func upgradeControlToTLS(timeout: TimeInterval) async throws {}

    func openDataChannel(host: String, port: Int, useTLS: Bool, timeout: TimeInterval) async throws -> any FTPDataChannel {
        let box = MockDataBox()
        nextDataBox = box
        return MockFTPDataChannel(box: box)
    }

    func readReply(timeout: TimeInterval) async throws -> FTPReply {
        FTPReply(code: 226, message: "226 Transfer complete")
    }

    func close() async {
        if let tracker, entered {
            entered = false
            await tracker.exit()
        }
    }
}

private final class MockSMBFileHandle: SMBFileHandleProtocol, @unchecked Sendable {
    private let data: Data

    init(data: Data) {
        self.data = data
    }

    func pread(offset: UInt64, length: Int) async throws -> Data {
        guard offset < UInt64(data.count), length > 0 else { return Data() }
        let start = Int(offset)
        let end = min(data.count, start + length)
        return data.subdata(in: start..<end)
    }

    func close() async {}
}

private actor MockSMBSession: SMBClientSession {
    private let shares: [String]
    private let entriesByPath: [String: [RemoteFileEntry]]
    private let filesByPath: [String: Data]

    init(shares: [String], entriesByPath: [String: [RemoteFileEntry]], filesByPath: [String: Data]) {
        self.shares = shares
        self.entriesByPath = entriesByPath
        self.filesByPath = filesByPath
    }

    func listShares() async throws -> [String] { shares }
    func connectShare(name: String) async throws {}
    func disconnectShare() async {}

    func listDirectory(atPath path: String) async throws -> [RemoteFileEntry] {
        entriesByPath[path] ?? []
    }

    func stat(atPath path: String) async throws -> RemoteFileEntry {
        if let data = filesByPath[path] {
            return RemoteFileEntry(
                name: (path as NSString).lastPathComponent,
                path: path,
                isDirectory: false,
                size: Int64(data.count)
            )
        }
        throw RemoteProviderError.notFound(path: path)
    }

    func openFileForReading(atPath path: String) async throws -> any SMBFileHandleProtocol {
        guard let data = filesByPath[path] else {
            throw RemoteProviderError.notFound(path: path)
        }
        return MockSMBFileHandle(data: data)
    }
}

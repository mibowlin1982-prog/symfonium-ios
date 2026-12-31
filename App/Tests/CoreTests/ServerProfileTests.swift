import XCTest
@testable import Core

final class ServerProfileTests: XCTestCase {
    func testServerProfileCodableRoundTrip() throws {
        let original = ServerProfile(
            name: "Home NAS",
            protocolType: .webdav,
            primaryHost: "192.168.1.50",
            fallbackHost: "my-nas.synology.me",
            port: 5006,
            useTLS: true,
            pinSelfSignedTLS: true,
            basePath: "/music",
            username: "audio_user",
            connectionTimeoutSeconds: 20.0,
            maxConcurrentConnections: 4
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: data)

        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.primaryHost, "192.168.1.50")
        XCTAssertEqual(decoded.fallbackHost, "my-nas.synology.me")
        XCTAssertTrue(decoded.pinSelfSignedTLS)
    }

    func testSynologyDS223WebDAVHTTPSPreset() {
        let preset = ServerProfile.synologyDS223Preset(
            protocolType: .webdav,
            primaryLANHost: "192.168.1.100",
            fallbackDDNSHost: "ds223.synology.me",
            useTLS: true,
            pinSelfSignedTLS: true,
            basePath: "/music",
            username: "nas"
        )

        XCTAssertEqual(preset.protocolType, .webdav)
        XCTAssertEqual(preset.port, 5006)
        XCTAssertTrue(preset.useTLS)
        XCTAssertTrue(preset.pinSelfSignedTLS)
        XCTAssertEqual(preset.maxConcurrentConnections, 4)
        XCTAssertGreaterThanOrEqual(preset.connectionTimeoutSeconds, 15.0)
        XCTAssertTrue(preset.ignoredDirectoryPatterns.contains("@eaDir"))
        XCTAssertTrue(preset.ignoredDirectoryPatterns.contains("#recycle"))
    }

    func testSynologyDS223SMBandFTPPresets() {
        let smb = ServerProfile.synologyDS223Preset(
            protocolType: .smb,
            primaryLANHost: "ds223.local",
            useTLS: true
        )
        XCTAssertEqual(smb.port, 445)
        XCTAssertFalse(smb.useTLS)
        XCTAssertFalse(smb.pinSelfSignedTLS)
        XCTAssertEqual(smb.maxConcurrentConnections, 4)

        let ftp = ServerProfile.synologyDS223Preset(
            protocolType: .ftp,
            primaryLANHost: "192.168.1.100",
            useTLS: false
        )
        XCTAssertEqual(ftp.port, 21)
        XCTAssertEqual(ftp.maxConcurrentConnections, 2)
    }

    func testQuickConnectDetectionAndGuardrails() {
        let qcProfile = ServerProfile(
            name: "Bad",
            protocolType: .webdav,
            primaryHost: "myid.quickconnect.to",
            connectionTimeoutSeconds: 5.0,
            maxConcurrentConnections: 99
        )

        XCTAssertTrue(qcProfile.usesQuickConnectHost)
        XCTAssertEqual(qcProfile.connectionTimeoutSeconds, 15.0)
        XCTAssertEqual(qcProfile.maxConcurrentConnections, 4)
    }

    func testTrackQualityBadgeFormatting() {
        let track = Track(
            serverID: UUID(),
            title: "Time",
            artistName: "Pink Floyd",
            filePath: "/music/Time.flac",
            audioFormat: "flac",
            bitrate: 2840,
            sampleRate: 96000,
            bitDepth: 24
        )
        XCTAssertEqual(track.formattedQualityBadge, "FLAC • 24-bit / 96 kHz • 2840 kbps")
    }

    func testServerProfileBackwardsCompatibleCodableDecode() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy NAS",
          "protocolType": "webdav",
          "primaryHost": "111.185.72.10",
          "port": 5006,
          "useTLS": true,
          "pinSelfSignedTLS": false,
          "basePath": "/music"
        }
        """
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.primaryHost, "111.185.72.10")
        XCTAssertEqual(decoded.port, 5006)
        XCTAssertFalse(decoded.allowSelfSignedForHost)
        XCTAssertEqual(decoded.effectiveLibraryFolders.count, 1)
        XCTAssertEqual(decoded.effectiveLibraryFolders.first?.path, "/music")
        XCTAssertEqual(decoded.effectiveLibraryFolders.first?.kind, .music)
    }
}

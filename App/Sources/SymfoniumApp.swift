import AudioEngine
import SymfoniumCarPlay
import Casting
import Core
import Features
import Foundation
import GRDB
import Indexer
import os
import RemoteProviders
import SwiftUI

/// Main SwiftUI application entry point for Symfonium iOS.
/// Wires `AppDatabase`, `AudioPlayerEngine`, `SymfoniumThemeEngine`,
/// `CastSessionCoordinator`, `CarPlayDependencies`, and `RootTabView`.
@main
@MainActor
public struct SymfoniumApp: App {
    private static let logger = Logger(subsystem: "com.symfonium.ios", category: "SymfoniumApp")

    private let database: AppDatabase
    private let offlineCacheManager: OfflineCacheManager
    private let artworkCache: ArtworkCache

    @State private var playerEngine: AudioPlayerEngine
    @State private var themeEngine: SymfoniumThemeEngine
    @State private var castCoordinator: CastSessionCoordinator

    public init() {
        let database = Self.makeDatabase()
        let offlineCacheManager = OfflineCacheManager()
        let artworkCache = ArtworkCache()
        let providerResolver = Self.makeProviderResolver(database: database)

        let playerEngine = AudioPlayerEngine(
            offlineCacheManager: offlineCacheManager,
            providerResolver: providerResolver
        )
        let themeEngine = SymfoniumThemeEngine()
        let castProxy = CastLocalStreamProxy(
            offlineCacheManager: offlineCacheManager,
            artworkCache: artworkCache,
            providerResolver: providerResolver
        )
        let castCoordinator = CastSessionCoordinator(
            proxy: castProxy,
            audioEngine: playerEngine,
            artworkCache: artworkCache
        )

        CarPlayDependencies.shared.configure(
            database: database,
            playerEngine: playerEngine,
            offlineCacheManager: offlineCacheManager,
            artworkCache: artworkCache
        )

        self.database = database
        self.offlineCacheManager = offlineCacheManager
        self.artworkCache = artworkCache
        self._playerEngine = State(initialValue: playerEngine)
        self._themeEngine = State(initialValue: themeEngine)
        self._castCoordinator = State(initialValue: castCoordinator)
    }

    public var body: some Scene {
        WindowGroup {
            RootTabView(
                database: database,
                playerEngine: playerEngine,
                artworkCache: artworkCache,
                themeEngine: themeEngine
            )
            .environment(castCoordinator)
        }
    }

    // MARK: - Dependency Builders

    private static func makeDatabase() -> AppDatabase {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dbPath = appSupport
            .appendingPathComponent("Symfonium", isDirectory: true)
            .appendingPathComponent("symfonium.sqlite", isDirectory: false)
            .path

        do {
            return try AppDatabase.makeOnDisk(at: dbPath)
        } catch {
            logger.error("Failed to open on-disk database at \(dbPath, privacy: .public): \(error.localizedDescription, privacy: .public). Falling back to in-memory database.")
            do {
                return try AppDatabase.makeInMemory()
            } catch {
                fatalError("Unable to initialize AppDatabase: \(error.localizedDescription)")
            }
        }
    }

    private static func makeProviderResolver(
        database: AppDatabase
    ) -> @Sendable (UUID) async -> (any RemoteMediaProvider)? {
        { serverID in
            let profile: ServerProfile? = try? await database.dbWriter.read { db in
                try ServerProfile.fetchOne(
                    db,
                    sql: "SELECT * FROM server_profiles WHERE id = ? AND is_enabled = 1",
                    arguments: [serverID.uuidString]
                )
            }
            guard let profile else { return nil }

            switch profile.protocolType {
            case .webdav:
                return WebDAVProvider(profile: profile)
            case .smb:
                return SMBProvider(profile: profile)
            case .ftp:
                return FTPProvider(profile: profile)
            }
        }
    }
}

import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import SwiftUI

/// Primary navigation tabs for `RootTabView`.
public enum RootTab: Hashable, Sendable {
    case home
    case library
    case folders
    case search
    case settings
}

/// Root navigation container integrating the 5-tab bar (Home, Library, Folders, Search, Settings),
/// floating `MiniPlayerBar`, and full-screen `NowPlayingView` expansion.
/// Supports Dynamic Type, Dark Mode, and Safe Area / Dynamic Island geometry.
public struct RootTabView: View {
    @State private var selectedTab: RootTab = .home
    @State private var isNowPlayingPresented: Bool = false
    @State private var themeEngine: SymfoniumThemeEngine

    private let database: AppDatabase
    private let playerEngine: AudioPlayerEngine
    private let artworkCache: ArtworkCache
    private let artworkDirectory: URL

    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        artworkCache: ArtworkCache = ArtworkCache(),
        themeEngine: SymfoniumThemeEngine = SymfoniumThemeEngine()
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self.artworkCache = artworkCache
        self._themeEngine = State(initialValue: themeEngine)

        let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.artworkDirectory = cachesRoot.appendingPathComponent("Artwork", isDirectory: true)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                HomeDashboardView(
                    database: database,
                    playerEngine: playerEngine,
                    artworkCache: artworkCache
                )
                .tabItem {
                    Label("Home", systemImage: "house.fill")
                }
                .tag(RootTab.home)

                LibraryView(
                    database: database,
                    playerEngine: playerEngine,
                    artworkCache: artworkCache
                )
                .tabItem {
                    Label("Library", systemImage: "music.note.house.fill")
                }
                .tag(RootTab.library)

                FolderBrowserView(
                    database: database,
                    playerEngine: playerEngine
                )
                .tabItem {
                    Label("Folders", systemImage: "folder.fill")
                }
                .tag(RootTab.folders)

                SearchView(
                    database: database,
                    playerEngine: playerEngine,
                    artworkCache: artworkCache
                )
                .tabItem {
                    Label("Search", systemImage: "magnifyingglass")
                }
                .tag(RootTab.search)

                NavigationStack {
                    ServerManagerView(
                        viewModel: ServerManagerViewModel(database: database)
                    )
                }
                .tabItem {
                    Label("Settings", systemImage: "gearshape.fill")
                }
                .tag(RootTab.settings)
            }

            if playerEngine.currentTrack != nil {
                MiniPlayerBar(
                    engine: playerEngine,
                    themeEngine: themeEngine,
                    artworkURLProvider: { track in
                        artworkURL(for: track, size: .grid300)
                    },
                    onExpand: {
                        isNowPlayingPresented = true
                    }
                )
                .padding(.horizontal, 10)
                .padding(.bottom, 54)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: playerEngine.currentTrack?.id)
        .task(id: playerEngine.currentTrack?.artworkHash) {
            await updateThemeForCurrentTrack()
        }
        .fullScreenCover(isPresented: $isNowPlayingPresented) {
            NowPlayingView(
                engine: playerEngine,
                themeEngine: themeEngine,
                artworkURLProvider: { track in
                    artworkURL(for: track, size: .nowPlaying1000)
                },
                onToggleFavorite: { track in
                    Task { await toggleFavorite(for: track) }
                }
            )
        }
    }

    // MARK: - Helpers

    private nonisolated func artworkURL(for track: Track, size: ArtworkSize) -> URL? {
        guard let hash = track.artworkHash, !hash.isEmpty else { return nil }
        let url = artworkDirectory.appendingPathComponent("\(hash)_\(size.filenameSuffix).jpg", isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func updateThemeForCurrentTrack() async {
        guard let track = playerEngine.currentTrack,
              let hash = track.artworkHash, !hash.isEmpty else {
            themeEngine.updateTheme(fromArtworkURL: nil, cacheKey: nil)
            return
        }
        let url = await artworkCache.cachedArtworkURL(albumHash: hash, size: .grid300)
        themeEngine.updateTheme(fromArtworkURL: url, cacheKey: hash)
    }

    private func toggleFavorite(for track: Track) async {
        let trackID = track.id.uuidString
        let nextValue = !track.isFavorite
        try? await database.dbWriter.write { db in
            try db.execute(
                sql: "UPDATE tracks SET is_favorite = ? WHERE id = ?",
                arguments: [nextValue, trackID]
            )
        }
    }
}

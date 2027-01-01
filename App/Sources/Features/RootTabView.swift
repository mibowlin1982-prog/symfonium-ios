import AudioEngine
import Casting
import Core
import Foundation
import Indexer
import SwiftUI

/// Primary 5-tab navigation matching Olein Player / Symfonium layout.
public enum RootTab: Int, CaseIterable, Identifiable, Hashable, Sendable {
    case home
    case albums
    case artists
    case songs
    case playlists

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .home: return "首頁"
        case .albums: return "專輯"
        case .artists: return "演出者"
        case .songs: return "歌曲"
        case .playlists: return "播放清單"
        }
    }

    public func systemImage(selected: Bool) -> String {
        switch self {
        case .home: return selected ? "house.fill" : "house"
        case .albums: return "record.circle"
        case .artists: return selected ? "person.3.fill" : "person.3"
        case .songs: return "music.note"
        case .playlists: return "music.note.list"
        }
    }
}

/// Root application shell for Olein Player.
/// Implements the 5-tab Symfonium pill-highlighted bottom bar, floating `MiniPlayerBar`
/// above the tab bar, full-screen `NowPlayingView`, and shared Cast / Search / Settings sheets.
public struct RootTabView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(CastSessionCoordinator.self) private var castCoordinator

    @State private var selectedTab: RootTab = .home
    @State private var homePath = NavigationPath()
    @State private var pendingAlbumNavigation: AlbumSummary?
    @State private var pendingArtistNavigation: ArtistSummary?

    @State private var isNowPlayingPresented = false
    @State private var isSettingsPresented = false
    @State private var settingsInitialDestination: SettingsDestination?
    @State private var isSearchPresented = false
    @State private var isCastPresented = false
    @State private var isFoldersPresented = false
    @State private var isQueuePresented = false

    private let artworkDirectory: URL

    public init() {
        let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.artworkDirectory = cachesRoot.appendingPathComponent("Artwork", isDirectory: true)
    }

    public var body: some View {
        ZStack {
            OlienPalette.background.ignoresSafeArea()

            activeTabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomChrome
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: selectedTab)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: env.activeTrackSelectionBar?.id)
        .animation(.easeInOut(duration: 0.25), value: env.playerEngine.currentTrack?.id)
        .onChange(of: selectedTab) { _, _ in
            env.activeTrackSelectionBar = nil
        }
        .task(id: env.playerEngine.currentTrack?.id) {
            await env.updateNowPlayingThemeAndArtwork(for: env.playerEngine.currentTrack)
        }
        .onChange(of: env.shouldPresentNowPlaying) { _, newValue in
            if newValue {
                isNowPlayingPresented = true
                env.shouldPresentNowPlaying = false
            }
        }
        .fullScreenCover(isPresented: $isNowPlayingPresented) {
            let dir = artworkDirectory
            NowPlayingView(
                engine: env.playerEngine,
                themeEngine: env.themeEngine,
                castDeviceName: castCoordinator.isConnected ? castCoordinator.connectedDeviceName : nil,
                isWakingNAS: env.playerEngine.playbackState == .loading,
                artworkURLProvider: { track in
                    Self.cachedArtworkURL(for: track, size: .nowPlaying1000, directory: dir)
                },
                onToggleFavorite: { track in
                    Task { _ = await env.toggleFavorite(for: track) }
                },
                onSelectAlbum: { track in
                    navigateToAlbum(for: track)
                },
                onSelectArtist: { track in
                    navigateToArtist(for: track)
                },
                onTapCast: {
                    isNowPlayingPresented = false
                    Task {
                        try? await Task.sleep(for: .milliseconds(220))
                        isCastPresented = true
                    }
                }
            )
        }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsHubView(initialDestination: settingsInitialDestination)
        }
        .sheet(isPresented: $isSearchPresented) {
            SearchView(onDismiss: { isSearchPresented = false })
        }
        .sheet(isPresented: $isCastPresented) {
            CastDevicePickerView(coordinator: castCoordinator)
        }
        .sheet(isPresented: $isFoldersPresented) {
            NavigationStack {
                FolderBrowserView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("關閉") { isFoldersPresented = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $isQueuePresented) {
            QueueTabView(
                onOpenSettings: openSettings,
                onOpenSearch: openSearch,
                onOpenCast: openCast
            )
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Tab Content

    @ViewBuilder
    private var activeTabContent: some View {
        switch selectedTab {
        case .home:
            NavigationStack(path: $homePath) {
                HomeDashboardView(
                    onSelectAlbum: { album in
                        homePath.append(album)
                    },
                    onOpenAlbumsTab: {
                        selectedTab = .albums
                    },
                    onOpenSongsTab: {
                        selectedTab = .songs
                    },
                    onOpenQueueTab: {
                        isQueuePresented = true
                    },
                    onOpenFolders: {
                        isFoldersPresented = true
                    },
                    onOpenSearch: openSearch,
                    onOpenCast: openCast,
                    onOpenSettings: openSettings,
                    onOpenAddSource: openAddSource
                )
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: AlbumSummary.self) { album in
                    AlbumDetailView(album: album)
                }
            }

        case .albums:
            AlbumsTabView(
                onOpenSettings: openSettings,
                onOpenSearch: openSearch,
                onOpenCast: openCast,
                externalAlbum: $pendingAlbumNavigation
            )

        case .artists:
            ArtistsTabView(
                onOpenSettings: openSettings,
                onOpenSearch: openSearch,
                onOpenCast: openCast,
                externalArtist: $pendingArtistNavigation
            )

        case .songs:
            SongsTabView(
                onOpenSettings: openSettings,
                onOpenSearch: openSearch,
                onOpenCast: openCast
            )

        case .playlists:
            PlaylistsTabView(
                onOpenSettings: openSettings,
                onOpenSearch: openSearch,
                onOpenCast: openCast
            )
        }
    }

    // MARK: - Floating Mini-Player & Pill Tab Bar

    private var bottomChrome: some View {
        let dir = artworkDirectory
        return VStack(spacing: 6) {
            if let selectionBar = env.activeTrackSelectionBar {
                FloatingTrackSelectionBar(
                    selectedCount: selectionBar.selectedCount,
                    totalCount: selectionBar.totalCount,
                    onSelectAllToggle: selectionBar.onSelectAllToggle,
                    onPlay: selectionBar.onPlay,
                    onPlayNext: selectionBar.onPlayNext,
                    onAddToQueue: selectionBar.onAddToQueue,
                    onAddToPlaylist: selectionBar.onAddToPlaylist,
                    onToggleFavorite: selectionBar.onToggleFavorite,
                    onCancel: selectionBar.onCancel
                )
            }

            if env.playerEngine.currentTrack != nil {
                MiniPlayerBar(
                    engine: env.playerEngine,
                    themeEngine: env.themeEngine,
                    artworkURLProvider: { track in
                        Self.cachedArtworkURL(for: track, size: .grid300, directory: dir)
                    },
                    onExpand: {
                        isNowPlayingPresented = true
                    }
                )
                .padding(.horizontal, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(spacing: 0) {
                ForEach(RootTab.allCases) { tab in
                    tabButton(for: tab)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(
                OlienPalette.tabBarBackground
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.06))
                            .frame(height: 0.5)
                    }
                    .ignoresSafeArea(edges: .bottom)
            )
        }
    }

    private func tabButton(for tab: RootTab) -> some View {
        let isSelected = (selectedTab == tab)
        return Button {
            if selectedTab == tab && tab == .home {
                homePath = NavigationPath()
            } else {
                selectedTab = tab
            }
        } label: {
            ZStack {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(OlienPalette.tabSelectedPill)
                        .frame(width: 54, height: 34)
                }

                Image(systemName: tab.systemImage(selected: isSelected))
                    .font(.system(size: 19, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? OlienPalette.tabSelectedForeground : Color.primary.opacity(0.68))
                    .symbolRenderingMode(.monochrome)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: - Actions

    private func openSettings() {
        settingsInitialDestination = nil
        isSettingsPresented = true
    }

    private func openAddSource() {
        settingsInitialDestination = .manageSources
        isSettingsPresented = true
    }

    private func openSearch() {
        isSearchPresented = true
    }

    private func openCast() {
        isCastPresented = true
    }

    private func navigateToAlbum(for track: Track) {
        isNowPlayingPresented = false
        Task {
            guard let album = await env.albumSummary(for: track) else { return }
            try? await Task.sleep(for: .milliseconds(220))
            pendingAlbumNavigation = album
            selectedTab = .albums
        }
    }

    private func navigateToArtist(for track: Track) {
        isNowPlayingPresented = false
        Task {
            guard let artist = await env.artistSummary(for: track) else { return }
            try? await Task.sleep(for: .milliseconds(220))
            pendingArtistNavigation = artist
            selectedTab = .artists
        }
    }

    // MARK: - Sendable Artwork Lookup

    private nonisolated static func cachedArtworkURL(
        for track: Track,
        size: ArtworkSize,
        directory: URL
    ) -> URL? {
        let hash: String
        if let existing = track.artworkHash, !existing.isEmpty {
            hash = existing
        } else {
            hash = ArtworkCache.albumHash(
                albumTitle: track.albumTitle,
                albumArtist: track.albumArtistName ?? track.artistName
            )
        }
        let url = directory.appendingPathComponent("\(hash)_\(size.filenameSuffix).jpg", isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

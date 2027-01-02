import AudioEngine
import Core
import Foundation
import Indexer
import SwiftUI

/// Customizable home section identifiers (also persisted in settings).
public enum HomeSectionKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case recentlyAdded = "recently_added"
    case quickActions = "quick_actions"
    case continueListening = "continue_listening"
    case lastPlayedAlbums = "last_played_albums"
    case rediscoverAlbums = "rediscover_albums"
    case favoriteSongs = "favorite_songs"
    case mostPlayedAlbums = "most_played_albums"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .recentlyAdded: return "最近新增的專輯"
        case .quickActions: return "快速動作"
        case .continueListening: return "繼續收聽"
        case .lastPlayedAlbums: return "上次播放的專輯"
        case .rediscoverAlbums: return "重新探索專輯"
        case .favoriteSongs: return "最愛的歌曲"
        case .mostPlayedAlbums: return "最常播放的專輯"
        }
    }
}

/// Olein-inspired Olein Player Home Dashboard matching the Traditional Chinese reference layout.
public struct HomeDashboardView: View {
    @Environment(AppEnvironment.self) private var env

    public var onSelectAlbum: ((AlbumSummary) -> Void)?
    public var onOpenAlbumsTab: (() -> Void)?
    public var onOpenSongsTab: (() -> Void)?
    public var onOpenQueueTab: (() -> Void)?
    public var onOpenFolders: (() -> Void)?
    public var onOpenSearch: (() -> Void)?
    public var onOpenCast: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onOpenAddSource: (() -> Void)?

    @State private var recentlyAddedAlbums: [AlbumSummary] = []
    @State private var continueTracks: [Track] = []
    @State private var lastPlayedAlbums: [AlbumSummary] = []
    @State private var rediscoverAlbums: [AlbumSummary] = []
    @State private var favoriteTracks: [Track] = []
    @State private var mostPlayedAlbums: [AlbumSummary] = []

    @State private var isLoading = false
    @State private var showFilterSheet = false
    @State private var onlyFavoritesFilter = false
    @State private var actionNotice: String?

    public init(
        onSelectAlbum: ((AlbumSummary) -> Void)? = nil,
        onOpenAlbumsTab: (() -> Void)? = nil,
        onOpenSongsTab: (() -> Void)? = nil,
        onOpenQueueTab: (() -> Void)? = nil,
        onOpenFolders: (() -> Void)? = nil,
        onOpenSearch: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil,
        onOpenAddSource: (() -> Void)? = nil
    ) {
        self.onSelectAlbum = onSelectAlbum
        self.onOpenAlbumsTab = onOpenAlbumsTab
        self.onOpenSongsTab = onOpenSongsTab
        self.onOpenQueueTab = onOpenQueueTab
        self.onOpenFolders = onOpenFolders
        self.onOpenSearch = onOpenSearch
        self.onOpenCast = onOpenCast
        self.onOpenSettings = onOpenSettings
        self.onOpenAddSource = onOpenAddSource
    }

    private var hasAnyContent: Bool {
        !recentlyAddedAlbums.isEmpty
            || !continueTracks.isEmpty
            || !lastPlayedAlbums.isEmpty
            || !rediscoverAlbums.isEmpty
            || !favoriteTracks.isEmpty
            || !mostPlayedAlbums.isEmpty
    }

    private var activeScanningState: (name: String, state: ScanState)? {
        for server in env.servers {
            if let state = env.scanStates[server.id], state.isScanning {
                return (server.name, state)
            }
        }
        return nil
    }

    private var failedScanState: (id: UUID, name: String, message: String)? {
        for server in env.servers {
            if case let .failed(msg) = env.scanStates[server.id] {
                return (server.id, server.name, msg)
            }
        }
        return nil
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                TopActionBar(
                    isFilterActive: onlyFavoritesFilter,
                    onFilter: { showFilterSheet = true },
                    onCast: onOpenCast,
                    onSearch: onOpenSearch,
                    onSettings: onOpenSettings
                ) {
                    HStack(spacing: 10) {
                        OleinPandaLogo(size: 46)
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Olein Player")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.top, 2)

                if let active = activeScanningState {
                    scanningBanner(name: active.name, state: active.state)
                } else if let failed = failedScanState {
                    scanErrorBanner(serverID: failed.id, name: failed.name, message: failed.message)
                }

                if let notice = actionNotice {
                    Text(notice)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(OleinPalette.primaryAccent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(OleinPalette.surface))
                        .padding(.horizontal, 16)
                        .transition(.opacity)
                }

                if env.servers.isEmpty && !hasAnyContent {
                    emptyServerHeroCard
                } else if !hasAnyContent && !isLoading {
                    emptyLibraryCard
                } else {
                    if !filteredRecentlyAdded.isEmpty {
                        recentlyAddedSection
                    }

                    quickActionsGrid

                    if !continueTracks.isEmpty {
                        continueListeningSection
                    }

                    if !lastPlayedAlbums.isEmpty {
                        lastPlayedAlbumsSection
                    }

                    if !rediscoverAlbums.isEmpty {
                        rediscoverAlbumsSection
                    }

                    if !favoriteTracks.isEmpty {
                        favoriteSongsSection
                    }

                    if !mostPlayedAlbums.isEmpty {
                        mostPlayedAlbumsSection
                    }
                }
            }
            .padding(.bottom, 24)
        }
        .background(OleinPalette.background.ignoresSafeArea())
        .refreshable {
            await env.refreshLibraryAndArtwork()
            await loadData(forceRandomRefresh: true)
        }
        .task(id: env.libraryVersion) {
            await loadData(forceRandomRefresh: rediscoverAlbums.isEmpty)
        }
        .confirmationDialog("首頁篩選", isPresented: $showFilterSheet, titleVisibility: .visible) {
            Button(onlyFavoritesFilter ? "顯示所有項目" : "僅顯示含最愛的專輯") {
                onlyFavoritesFilter.toggle()
            }
            Button("重新隨機探索專輯") {
                Task { await refreshRediscover() }
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Filtered Collections

    private var filteredRecentlyAdded: [AlbumSummary] {
        if onlyFavoritesFilter {
            return recentlyAddedAlbums.filter(\.hasFavoriteTrack)
        }
        return recentlyAddedAlbums
    }

    // MARK: - Empty States

    private var emptyServerHeroCard: some View {
        VStack(spacing: 18) {
            OleinPandaLogo(size: 88)
                .padding(.top, 8)

            VStack(spacing: 6) {
                Text("歡迎使用 Olein Player")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)

                Text("尚未新增任何媒體源。連接您的 Synology NAS、WebDAV、SMB 或 FTP 伺服器，開始享受高音質音樂庫。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            .padding(.horizontal, 8)

            Button {
                if let onOpenAddSource {
                    onOpenAddSource()
                } else {
                    onOpenSettings?()
                }
            } label: {
                Label("新增媒體源", systemImage: "plus.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(
                        RoundedRectangle(cornerRadius: OleinRadius.card, style: .continuous)
                            .fill(OleinPalette.primaryAccent)
                    )
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: OleinRadius.sheet, style: .continuous)
                .fill(OleinPalette.surfaceElevated)
                .shadow(color: Color.black.opacity(0.06), radius: 12, x: 0, y: 4)
        )
        .padding(.horizontal, 16)
        .padding(.top, 18)
    }

    private var emptyLibraryCard: some View {
        VStack(spacing: 16) {
            OleinPandaLogo(size: 68)
            Text("媒體庫目前沒有音樂")
                .font(.headline.weight(.bold))
                .foregroundStyle(.primary)
            Text("已連結 \(env.servers.count) 個媒體源，請掃描資料夾以建立專輯與歌曲索引。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                Button {
                    Task { await env.rescanAll() }
                } label: {
                    Label("立即掃描", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(OleinPalette.quickActionForeground)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(
                            Capsule().fill(OleinPalette.quickActionFill)
                        )
                }
                .buttonStyle(.plain)

                Button {
                    if let onOpenAddSource {
                        onOpenAddSource()
                    } else {
                        onOpenSettings?()
                    }
                } label: {
                    Text("管理媒體源")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(
                            Capsule().fill(OleinPalette.surface)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: OleinRadius.sheet, style: .continuous)
                .fill(OleinPalette.surfaceElevated)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - Scan Status Banners

    private func scanningBanner(name: String, state: ScanState) -> some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("正在掃描 \(name)…")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if case let .scanning(done, total) = state {
                    if let total, total > 0 {
                        Text("已處理 \(done) / \(total) 首")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("已處理 \(done) 個項目")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: OleinRadius.card, style: .continuous)
                .fill(OleinPalette.surface)
        )
        .padding(.horizontal, 16)
    }

    private func scanErrorBanner(serverID: UUID, name: String, message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(OleinPalette.settingsAccent)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(name) 掃描失敗")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("重試") {
                Task { await env.rescan(serverID: serverID) }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: OleinRadius.card, style: .continuous)
                .fill(OleinPalette.surface)
        )
        .padding(.horizontal, 16)
    }

    // MARK: - Sections (matching Olein screenshots)

    private var recentlyAddedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "最近新增的專輯", action: onOpenAlbumsTab)

            let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(filteredRecentlyAdded.prefix(8)) { album in
                    AlbumCard(
                        summary: album,
                        style: .compact,
                        showPlayButton: true,
                        cornerRadius: OleinRadius.tile,
                        onTap: {
                            onSelectAlbum?(album)
                        },
                        onPlay: {
                            playAlbum(album)
                        }
                    )
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var quickActionsGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]

        return LazyVGrid(columns: columns, spacing: 10) {
            quickActionButton(title: "歌曲混音", systemImage: "shuffle") {
                Task {
                    let tracks = await env.randomTracks(limit: 50)
                    guard !tracks.isEmpty else {
                        showNotice("尚無可播放的歌曲")
                        return
                    }
                    await env.play(tracks: tracks, startIndex: 0)
                }
            }
            quickActionButton(title: "專輯混音", systemImage: "record.circle") {
                Task {
                    let picks = await env.randomAlbums(limit: 1)
                    if let album = picks.first {
                        playAlbum(album)
                    } else {
                        showNotice("尚無可播放的專輯")
                    }
                }
            }
            quickActionButton(title: "時代混音", systemImage: "calendar") {
                Task {
                    let tracks = await fetchEraMix()
                    guard !tracks.isEmpty else {
                        showNotice("尚無可播放的歌曲")
                        return
                    }
                    await env.play(tracks: tracks, startIndex: 0)
                }
            }
            quickActionButton(title: "歌手混音", systemImage: "music.mic") {
                Task {
                    let tracks = await fetchArtistMix()
                    guard !tracks.isEmpty else {
                        showNotice("尚無可播放的歌曲")
                        return
                    }
                    await env.play(tracks: tracks, startIndex: 0)
                }
            }
            quickActionButton(title: "佇列", systemImage: "list.bullet.indent") {
                onOpenQueueTab?()
            }
            quickActionButton(title: "媒體庫", systemImage: "music.note.list") {
                if let onOpenFolders {
                    onOpenFolders()
                } else {
                    onOpenAlbumsTab?()
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private func quickActionButton(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(OleinPalette.quickActionForeground)
                    .frame(width: 22)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(OleinPalette.quickActionForeground)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: OleinRadius.card, style: .continuous)
                    .fill(OleinPalette.quickActionFill)
            )
            .contentShape(RoundedRectangle(cornerRadius: OleinRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var continueListeningSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "繼續收聽", action: onOpenSongsTab)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(Array(continueTracks.prefix(10).enumerated()), id: \.element.id) { index, track in
                        let prefix: String? = track.trackNumber.map { "\($0)" }
                        ContinueListeningCard(
                            track: track,
                            subtitlePrefix: prefix,
                            onTap: {
                                Task { await env.play(tracks: continueTracks, startIndex: index) }
                            },
                            onPlay: {
                                Task { await env.play(tracks: continueTracks, startIndex: index) }
                            }
                        )
                        .containerRelativeFrame(.horizontal) { width, _ in
                            max(240, min(320, width * 0.78))
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var lastPlayedAlbumsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "上次播放的專輯", action: onOpenAlbumsTab)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(lastPlayedAlbums.prefix(12)) { album in
                        AlbumCard(
                            summary: album,
                            style: .standard,
                            showPlayButton: true,
                            cornerRadius: OleinRadius.tile,
                            onTap: { onSelectAlbum?(album) },
                            onPlay: { playAlbum(album) }
                        )
                        .containerRelativeFrame(.horizontal) { width, _ in
                            max(118, (width - 56) / 2.55)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var rediscoverAlbumsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "重新探索專輯") {
                Task { await refreshRediscover() }
            }

            let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(rediscoverAlbums.prefix(6)) { album in
                    AlbumCard(
                        summary: album,
                        style: .compact,
                        showPlayButton: false,
                        cornerRadius: OleinRadius.tile,
                        onTap: { onSelectAlbum?(album) },
                        onPlay: { playAlbum(album) }
                    )
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var favoriteSongsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "最愛的歌曲", action: onOpenSongsTab)

            VStack(spacing: 4) {
                ForEach(Array(favoriteTracks.prefix(6).enumerated()), id: \.element.id) { index, track in
                    HStack(spacing: 4) {
                        TrackListRow(
                            track: track,
                            showFavoriteHeart: true,
                            trailingPadding: 4,
                            onTap: {
                                Task { await env.play(tracks: favoriteTracks, startIndex: index) }
                            },
                            onToggleFavorite: {
                                Task {
                                    _ = await env.toggleFavorite(for: track)
                                    favoriteTracks = await env.favoriteTracks(limit: 12)
                                }
                            },
                            onMenu: nil
                        )

                        Menu {
                            Button("立即播放", systemImage: "play.fill") {
                                Task { await env.play(tracks: favoriteTracks, startIndex: index) }
                            }
                            Button("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward") {
                                env.playNext(track)
                                showNotice("已加入下一首播放")
                            }
                            Button("加入佇列", systemImage: "text.badge.plus") {
                                env.enqueue([track])
                                showNotice("已加入佇列")
                            }
                            Button("取消最愛", systemImage: "heart.slash") {
                                Task {
                                    _ = await env.toggleFavorite(for: track)
                                    favoriteTracks = await env.favoriteTracks(limit: 12)
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .rotationEffect(.degrees(90))
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 44)
                                .contentShape(Rectangle())
                        }
                        .padding(.trailing, 8)
                        .accessibilityLabel("更多選項")
                    }
                }
            }
        }
    }

    private var mostPlayedAlbumsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "最常播放的專輯", action: onOpenAlbumsTab)

            VStack(spacing: 4) {
                ForEach(mostPlayedAlbums.prefix(6)) { album in
                    HStack(spacing: 4) {
                        AlbumCard(
                            summary: album,
                            style: .row,
                            showPlayButton: false,
                            rowTrailingPadding: 4,
                            onTap: { onSelectAlbum?(album) },
                            onPlay: { playAlbum(album) },
                            onMenu: nil
                        )

                        Menu {
                            Button("播放專輯", systemImage: "play.fill") {
                                playAlbum(album)
                            }
                            Button("加入佇列", systemImage: "text.badge.plus") {
                                Task {
                                    let tracks = await env.tracks(inAlbum: album.id)
                                    env.enqueue(tracks)
                                    showNotice("已加入 \(tracks.count) 首歌曲至佇列")
                                }
                            }
                            Button("檢視專輯", systemImage: "record.circle") {
                                onSelectAlbum?(album)
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .rotationEffect(.degrees(90))
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 44)
                                .contentShape(Rectangle())
                        }
                        .padding(.trailing, 8)
                        .accessibilityLabel("更多選項")
                    }
                }
            }
        }
    }

    // MARK: - Data & Actions

    private func loadData(forceRandomRefresh: Bool) async {
        isLoading = true
        async let recentAdded = env.recentlyAddedAlbums(limit: 8)
        async let lastPlayed = env.lastPlayedAlbums(limit: 12)
        async let mostPlayed = env.mostPlayedAlbums(limit: 8)
        async let favorites = env.favoriteTracks(limit: 12)
        async let recentSongs = env.songs(sort: .playCount, ascending: false, limit: 12)

        let added = await recentAdded
        let played = await lastPlayed
        let top = await mostPlayed
        let favs = await favorites
        let songs = await recentSongs

        recentlyAddedAlbums = added
        lastPlayedAlbums = played
        mostPlayedAlbums = top
        favoriteTracks = favs
        continueTracks = songs.filter { $0.lastPlayedAt != nil }
        if continueTracks.isEmpty {
            continueTracks = Array(songs.prefix(8))
        }

        if forceRandomRefresh || rediscoverAlbums.isEmpty {
            rediscoverAlbums = await env.randomAlbums(limit: 6)
        }
        isLoading = false
    }

    private func refreshRediscover() async {
        rediscoverAlbums = await env.randomAlbums(limit: 6)
    }

    private func playAlbum(_ album: AlbumSummary) {
        Task {
            let tracks = await env.tracks(inAlbum: album.id)
            guard !tracks.isEmpty else {
                showNotice("此專輯目前沒有歌曲")
                return
            }
            await env.play(tracks: tracks, startIndex: 0)
        }
    }

    private func fetchArtistMix() async -> [Track] {
        let allArtists = await env.artists()
        let knownArtists = allArtists.filter {
            $0.trackCount > 0 && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "unknown artist"
        }
        let multiTrackArtists = knownArtists.filter { $0.trackCount >= 2 }
        let pool = !multiTrackArtists.isEmpty ? multiTrackArtists : (!knownArtists.isEmpty ? knownArtists : allArtists.filter { $0.trackCount > 0 })
        guard let picked = pool.randomElement() else {
            return await env.randomTracks(limit: 40)
        }
        let artistTracks = await env.tracks(forArtist: picked.id).shuffled()
        guard !artistTracks.isEmpty else {
            return await env.randomTracks(limit: 40)
        }
        showNotice("歌手混音：\(picked.name)（\(artistTracks.count) 首）")
        return artistTracks
    }

    private func fetchEraMix() async -> [Track] {
        let all = await env.randomTracks(limit: 120)
        let years = Array(Set(all.compactMap { $0.year }.filter { $0 >= 1950 }))
        guard let targetYear = years.randomElement() else {
            return Array(all.prefix(40))
        }
        let decadeStart = (targetYear / 10) * 10
        let eraTracks = all.filter {
            guard let y = $0.year else { return false }
            return y >= decadeStart && y < decadeStart + 10
        }
        if eraTracks.isEmpty {
            return Array(all.prefix(40))
        }
        showNotice("時代混音：\(decadeStart)s")
        return eraTracks
    }

    private func showNotice(_ message: String) {
        withAnimation { actionNotice = message }
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if actionNotice == message {
                withAnimation { actionNotice = nil }
            }
        }
    }
}

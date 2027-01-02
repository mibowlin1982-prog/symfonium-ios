import AudioEngine
import Core
import Indexer
import SwiftUI

/// Primary `歌曲` tab view with action row, sorting, filtering, multi-select,
/// heart favorites toggle, and per-track overflow menu.
public struct SongsTabView: View {
    @Environment(AppEnvironment.self) private var env

    public var onOpenSettings: (() -> Void)?
    public var onOpenSearch: (() -> Void)?
    public var onOpenCast: (() -> Void)?

    @State private var songs: [Track] = []
    @State private var genres: [String] = []
    @State private var sortOption: SongSortOption = .title
    @State private var sortAscending: Bool = true
    @State private var favoriteOnly: Bool = false
    @State private var losslessOnly: Bool = false
    @State private var offlineOnly: Bool = false
    @State private var selectedGenre: String?
    @State private var showFilterBar: Bool = false
    @State private var isMultiSelecting: Bool = false
    @State private var selectedTrackIDs: Set<UUID> = []
    @State private var selectionBarOwnerID = UUID()
    @State private var isLoading: Bool = true
    @State private var isPresentingSearch: Bool = false
    @State private var navigationAlbum: AlbumSummary?
    @State private var navigationArtist: ArtistSummary?
    @State private var toastMessage: String?
    @State private var playlistPickerTrack: Track?
    @State private var batchPlaylistTarget: PlaylistBatchTarget?

    public init(
        onOpenSettings: (() -> Void)? = nil,
        onOpenSearch: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil
    ) {
        self.onOpenSettings = onOpenSettings
        self.onOpenSearch = onOpenSearch
        self.onOpenCast = onOpenCast
    }

    private var hasActiveFilter: Bool {
        favoriteOnly || losslessOnly || offlineOnly || (selectedGenre?.isEmpty == false)
    }

    private var filteredSongs: [Track] {
        songs.filter { track in
            if losslessOnly && !LibraryFilterState.isLosslessFormat(track.audioFormat, bitDepth: track.bitDepth) {
                return false
            }
            if offlineOnly && !track.isOfflineAvailable {
                return false
            }
            return true
        }
    }

    private var queryTaskKey: String {
        "\(env.libraryVersion)|\(sortOption.rawValue)|\(sortAscending)|\(favoriteOnly)|\(selectedGenre ?? "")"
    }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    TopActionBar(
                        title: "歌曲",
                        systemImage: "music.note",
                        isFilterActive: hasActiveFilter,
                        onFilter: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showFilterBar.toggle()
                            }
                        },
                        onCast: onOpenCast,
                        onSearch: handleSearchTap,
                        onSettings: onOpenSettings
                    )

                    LibraryActionRow(
                        isDisabled: filteredSongs.isEmpty,
                        onPlayAll: { playAll(shuffled: false) },
                        onShuffle: { playAll(shuffled: true) },
                        onPlayNext: {
                            let list = filteredSongs
                            guard !list.isEmpty else { return }
                            env.playerEngine.queue.playNext(list)
                            showToast("已將 \(list.count) 首加入下一首")
                        },
                        onAddToQueue: {
                            let list = filteredSongs
                            guard !list.isEmpty else { return }
                            env.enqueue(list)
                            showToast("已將 \(list.count) 首加入佇列")
                        },
                        onMix: {
                            Task {
                                let tracks = await env.randomTracks(limit: 50)
                                guard !tracks.isEmpty else { return }
                                await env.play(tracks: tracks, startIndex: 0)
                                showToast("已開始歌曲混音")
                            }
                        }
                    )

                    sortAndToolsRow

                    LibraryScanningBanner()

                    if showFilterBar || hasActiveFilter {
                        inlineFilterChips
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    contentSection
                }
                .background(OleinPalette.background.ignoresSafeArea())

                if let toastMessage {
                    LibraryToastBanner(message: toastMessage)
                }
            }
            .onDisappear {
                env.clearTrackSelectionBar(ownerID: selectionBarOwnerID)
            }
            .onChange(of: filteredSongs.count) { _, _ in
                if isMultiSelecting {
                    syncSelectionBar()
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(item: $navigationAlbum) { album in
                AlbumDetailView(album: album)
            }
            .navigationDestination(item: $navigationArtist) { artist in
                ArtistDetailView(artist: artist)
            }
            .sheet(isPresented: $isPresentingSearch) {
                SearchView(onDismiss: { isPresentingSearch = false })
            }
            .sheet(item: $playlistPickerTrack) { track in
                PlaylistPickerSheet(
                    track: track,
                    queueTracks: [],
                    artworkURLProvider: PlaylistArtworkLookup.provider(size: .grid300)
                )
            }
            .sheet(item: $batchPlaylistTarget) { target in
                BatchAddToPlaylistSheet(target: target) { message in
                    exitMultiSelect()
                    showToast(message)
                }
            }
            .task(id: queryTaskKey) {
                await loadSongs()
            }
        }
    }

    private var sortAndToolsRow: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(SongSortOption.allCases) { option in
                    Button {
                        if sortOption == option {
                            sortAscending.toggle()
                        } else {
                            sortOption = option
                            sortAscending = (option == .title || option == .artist || option == .album)
                        }
                    } label: {
                        HStack {
                            Text(option.displayName)
                            if sortOption == option {
                                Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(sortOption.displayName)
                        .font(.subheadline.weight(.medium))
                    Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("排序：\(sortOption.displayName)")

            Spacer(minLength: 8)

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showFilterBar.toggle()
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(hasActiveFilter ? OleinPalette.primaryAccent : .secondary)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("篩選歌曲")

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isMultiSelecting.toggle()
                    if !isMultiSelecting {
                        selectedTrackIDs.removeAll()
                    }
                }
                syncSelectionBar()
            } label: {
                Image(systemName: isMultiSelecting ? "checklist.checked" : "checklist")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isMultiSelecting ? OleinPalette.primaryAccent : .secondary)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("多選歌曲")

            Button {
                handleSearchTap()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜尋歌曲")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private var inlineFilterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FilterChipButton(
                    title: "我的最愛",
                    systemImage: favoriteOnly ? "heart.fill" : "heart",
                    isSelected: favoriteOnly
                ) {
                    favoriteOnly.toggle()
                }

                FilterChipButton(
                    title: "無損音質",
                    systemImage: "waveform",
                    isSelected: losslessOnly
                ) {
                    losslessOnly.toggle()
                }

                FilterChipButton(
                    title: "離線可用",
                    systemImage: offlineOnly ? "arrow.down.circle.fill" : "arrow.down.circle",
                    isSelected: offlineOnly
                ) {
                    offlineOnly.toggle()
                }

                if !genres.isEmpty {
                    Menu {
                        Button {
                            selectedGenre = nil
                        } label: {
                            HStack {
                                Text("所有曲風")
                                if selectedGenre == nil {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                        Divider()
                        ForEach(genres, id: \.self) { genre in
                            Button {
                                selectedGenre = genre
                            } label: {
                                HStack {
                                    Text(genre)
                                    if selectedGenre == genre {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        let active = selectedGenre != nil
                        HStack(spacing: 5) {
                            Image(systemName: "guitars")
                            Text(selectedGenre ?? "曲風")
                            Image(systemName: "chevron.down")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .foregroundStyle(active ? OleinPalette.quickActionForeground : .primary)
                        .background(
                            active ? OleinPalette.quickActionFill : OleinPalette.surface,
                            in: Capsule()
                        )
                    }
                }

                if hasActiveFilter {
                    Button {
                        favoriteOnly = false
                        losslessOnly = false
                        offlineOnly = false
                        selectedGenre = nil
                    } label: {
                        Label("清除", systemImage: "xmark.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .foregroundStyle(.secondary)
                            .background(OleinPalette.surface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private var contentSection: some View {
        let visible = filteredSongs
        if isLoading && songs.isEmpty {
            ProgressView("載入歌曲中…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visible.isEmpty {
            ScrollView {
                LibraryEmptyStateView(
                    systemImage: "music.note",
                    title: hasActiveFilter ? "沒有符合條件的歌曲" : "尚無歌曲",
                    message: hasActiveFilter
                        ? "請調整篩選條件後再試。"
                        : "新增媒體源並掃描音樂庫後即可瀏覽歌曲。",
                    buttonTitle: hasActiveFilter ? "清除篩選" : (onOpenSettings != nil ? "前往設定" : nil),
                    action: hasActiveFilter ? {
                        favoriteOnly = false
                        losslessOnly = false
                        offlineOnly = false
                        selectedGenre = nil
                    } : onOpenSettings
                )
            }
            .refreshable {
                await env.refreshLibraryAndArtwork()
                await loadSongs()
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, track in
                        let isCurrent = env.playerEngine.currentTrack?.id == track.id
                        LibraryTrackRow(
                            track: track,
                            artworkHash: env.effectiveArtworkHash(for: track),
                            showArtwork: true,
                            showAlbumInSubtitle: true,
                            isCurrentlyPlaying: isCurrent,
                            isMultiSelecting: isMultiSelecting,
                            isSelected: selectedTrackIDs.contains(track.id),
                            onTap: {
                                if isMultiSelecting {
                                    toggleSelection(track.id)
                                } else {
                                    Task { await env.play(tracks: visible, startIndex: index) }
                                }
                            },
                            onLongPress: {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                                    isMultiSelecting = true
                                    selectedTrackIDs.insert(track.id)
                                }
                                syncSelectionBar()
                            },
                            onToggleFavorite: {
                                Task {
                                    let updated = await env.toggleFavorite(for: track)
                                    if let idx = songs.firstIndex(where: { $0.id == track.id }) {
                                        songs[idx].isFavorite = updated
                                    }
                                }
                            },
                            onPlayNext: {
                                env.playNext(track)
                                showToast("已加入下一首播放")
                            },
                            onAddToQueue: {
                                env.enqueue([track])
                                showToast("已加入佇列")
                            },
                            onAddToPlaylist: {
                                playlistPickerTrack = track
                            },
                            onGoToAlbum: track.albumID.map { albumID in
                                {
                                    navigationAlbum = AlbumSummary(
                                        id: albumID,
                                        title: LibraryFormatters.safeAlbumTitle(track.albumTitle),
                                        albumArtist: track.albumArtistName ?? track.artistName,
                                        artistID: track.artistID,
                                        year: track.year,
                                        genre: track.genre,
                                        artworkHash: track.artworkHash
                                    )
                                }
                            },
                            onGoToArtist: track.artistID.map { artistID in
                                {
                                    navigationArtist = ArtistSummary(
                                        id: artistID,
                                        name: track.albumArtistName ?? track.artistName,
                                        artworkHash: track.artworkHash
                                    )
                                }
                            }
                        )
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 118)
            }
            .refreshable {
                await env.refreshLibraryAndArtwork()
                await loadSongs()
            }
        }
    }

    // MARK: - Actions & Data

    private func handleSearchTap() {
        if let onOpenSearch {
            onOpenSearch()
        } else {
            isPresentingSearch = true
        }
    }

    private func toggleSelection(_ id: UUID) {
        if selectedTrackIDs.contains(id) {
            selectedTrackIDs.remove(id)
        } else {
            selectedTrackIDs.insert(id)
        }
        syncSelectionBar()
    }

    private enum BatchAction {
        case play, playNext, enqueue
    }

    private func performBatch(_ action: BatchAction) {
        let chosen = filteredSongs.filter { selectedTrackIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        switch action {
        case .play:
            Task { await env.play(tracks: chosen, startIndex: 0) }
        case .playNext:
            env.playerEngine.queue.playNext(chosen)
            showToast("已將 \(chosen.count) 首加入下一首")
        case .enqueue:
            env.enqueue(chosen)
            showToast("已將 \(chosen.count) 首加入佇列")
        }
        exitMultiSelect()
    }

    private func performBatchFavorite() {
        let chosen = filteredSongs.filter { selectedTrackIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let shouldFavorite = chosen.contains { !$0.isFavorite }
        Task {
            for track in chosen {
                if let idx = songs.firstIndex(where: { $0.id == track.id }),
                   songs[idx].isFavorite != shouldFavorite {
                    songs[idx].isFavorite = await env.toggleFavorite(for: songs[idx])
                }
            }
            showToast(shouldFavorite ? "已將 \(chosen.count) 首加入最愛" : "已取消 \(chosen.count) 首最愛")
        }
        exitMultiSelect()
    }

    private func openSelectedSongsPlaylistPicker() {
        let chosen = filteredSongs.filter { selectedTrackIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }
        batchPlaylistTarget = PlaylistBatchTarget(
            title: "已選 \(chosen.count) 首歌曲",
            subtitle: "歌曲庫",
            tracks: chosen,
            suggestedPlaylistName: nil,
            artworkHash: chosen.first.map { env.effectiveArtworkHash(for: $0) }
        )
    }

    private func exitMultiSelect() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isMultiSelecting = false
            selectedTrackIDs.removeAll()
        }
        env.clearTrackSelectionBar(ownerID: selectionBarOwnerID)
    }

    private func syncSelectionBar() {
        guard isMultiSelecting else {
            env.clearTrackSelectionBar(ownerID: selectionBarOwnerID)
            return
        }
        let visible = filteredSongs
        env.activeTrackSelectionBar = TrackSelectionBarModel(
            id: selectionBarOwnerID,
            selectedCount: selectedTrackIDs.count,
            totalCount: visible.count,
            onSelectAllToggle: {
                if selectedTrackIDs.count == visible.count {
                    selectedTrackIDs.removeAll()
                } else {
                    selectedTrackIDs = Set(visible.map(\.id))
                }
                syncSelectionBar()
            },
            onPlay: { performBatch(.play) },
            onPlayNext: { performBatch(.playNext) },
            onAddToQueue: { performBatch(.enqueue) },
            onAddToPlaylist: { openSelectedSongsPlaylistPicker() },
            onToggleFavorite: { performBatchFavorite() },
            onCancel: { exitMultiSelect() }
        )
    }

    private func loadSongs() async {
        isLoading = true
        async let fetchedSongs = env.songs(
            sort: sortOption,
            ascending: sortAscending,
            favoriteOnly: favoriteOnly,
            genre: selectedGenre
        )
        async let fetchedGenres = env.allGenres()
        songs = await fetchedSongs
        genres = await fetchedGenres
        isLoading = false
    }

    private func playAll(shuffled: Bool) {
        let list = filteredSongs
        guard !list.isEmpty else { return }
        let startIndex = shuffled ? Int.random(in: 0..<list.count) : 0
        Task { await env.play(tracks: list, startIndex: startIndex, shuffleMode: shuffled ? .queue : .off) }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = text
        }
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            await MainActor.run {
                if toastMessage == text {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        toastMessage = nil
                    }
                }
            }
        }
    }
}

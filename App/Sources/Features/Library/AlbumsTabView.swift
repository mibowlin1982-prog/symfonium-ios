import AudioEngine
import Core
import Indexer
import SwiftUI

/// Primary `所有專輯` tab view matching the Olein screenshot layout.
public struct AlbumsTabView: View {
    @Environment(AppEnvironment.self) private var env

    public var onOpenSettings: (() -> Void)?
    public var onOpenSearch: (() -> Void)?
    public var onOpenCast: (() -> Void)?
    public var externalAlbum: Binding<AlbumSummary?>?

    @State private var path = NavigationPath()
    @State private var albums: [AlbumSummary] = []
    @State private var genres: [String] = []
    @State private var sortOption: AlbumSortOption = .addedDate
    @State private var sortAscending: Bool = true
    @State private var favoriteOnly: Bool = false
    @State private var selectedGenre: String?
    @State private var showFilterBar: Bool = false
    @State private var isGridView: Bool = true
    @State private var isMultiSelecting: Bool = false
    @State private var selectedAlbumIDs: Set<UUID> = []
    @State private var isLoading: Bool = true
    @State private var isPresentingSearch: Bool = false
    @State private var toastMessage: String?
    @State private var batchPlaylistTarget: PlaylistBatchTarget?

    public init(
        onOpenSettings: (() -> Void)? = nil,
        onOpenSearch: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil,
        externalAlbum: Binding<AlbumSummary?>? = nil
    ) {
        self.onOpenSettings = onOpenSettings
        self.onOpenSearch = onOpenSearch
        self.onOpenCast = onOpenCast
        self.externalAlbum = externalAlbum
    }

    private var hasActiveFilter: Bool {
        favoriteOnly || (selectedGenre?.isEmpty == false)
    }

    private var queryTaskKey: String {
        "\(env.libraryVersion)|\(sortOption.rawValue)|\(sortAscending)|\(favoriteOnly)|\(selectedGenre ?? "")"
    }

    private let threeColumns: [GridItem] = [
        GridItem(.flexible(minimum: 84), spacing: 12),
        GridItem(.flexible(minimum: 84), spacing: 12),
        GridItem(.flexible(minimum: 84), spacing: 12)
    ]

    public var body: some View {
        NavigationStack(path: $path) {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    TopActionBar(
                        title: "所有專輯",
                        systemImage: "record.circle",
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
                        isDisabled: albums.isEmpty,
                        onPlayAll: { playAll(shuffled: false) },
                        onShuffle: { playAll(shuffled: true) },
                        onPlayNext: { playNextAll() },
                        onAddToQueue: { enqueueAll() },
                        onMix: { playMix() }
                    )

                    sortAndToolsRow

                    LibraryScanningBanner()

                    if showFilterBar || hasActiveFilter {
                        inlineFilterChips
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    if isMultiSelecting {
                        LibraryMultiSelectBar(
                            selectedCount: selectedAlbumIDs.count,
                            onSelectAll: {
                                if selectedAlbumIDs.count == albums.count {
                                    selectedAlbumIDs.removeAll()
                                } else {
                                    selectedAlbumIDs = Set(albums.map(\.id))
                                }
                            },
                            onPlay: { performMultiSelectAction(.play) },
                            onPlayNext: { performMultiSelectAction(.playNext) },
                            onAddToQueue: { performMultiSelectAction(.enqueue) },
                            onAddToPlaylist: { performMultiSelectAction(.addToPlaylist) },
                            onCancel: {
                                isMultiSelecting = false
                                selectedAlbumIDs.removeAll()
                            }
                        )
                    }

                    contentSection
                }
                .background(OleinPalette.background.ignoresSafeArea())

                if let toastMessage {
                    LibraryToastBanner(message: toastMessage)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: AlbumSummary.self) { album in
                AlbumDetailView(album: album)
            }
            .sheet(isPresented: $isPresentingSearch) {
                SearchView(onDismiss: { isPresentingSearch = false })
            }
            .sheet(item: $batchPlaylistTarget) { target in
                BatchAddToPlaylistSheet(target: target) { message in
                    showToast(message)
                }
            }
            .task(id: queryTaskKey) {
                await loadAlbums()
                consumeExternalAlbum()
            }
            .onChange(of: externalAlbum?.wrappedValue) { _, _ in
                consumeExternalAlbum()
            }
        }
    }

    private func consumeExternalAlbum() {
        guard let album = externalAlbum?.wrappedValue else { return }
        externalAlbum?.wrappedValue = nil
        var nextPath = NavigationPath()
        nextPath.append(album)
        path = nextPath
    }

    // MARK: - Sort & Tools Row

    private var sortAndToolsRow: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(AlbumSortOption.allCases) { option in
                    Button {
                        if sortOption == option {
                            sortAscending.toggle()
                        } else {
                            sortOption = option
                            sortAscending = (option == .title || option == .artist)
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

            toolIconButton(
                systemImage: "line.3.horizontal.decrease",
                tint: hasActiveFilter ? OleinPalette.primaryAccent : .secondary,
                label: "篩選"
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showFilterBar.toggle()
                }
            }

            toolIconButton(
                systemImage: isGridView ? "square.grid.2x2" : "list.bullet",
                tint: .secondary,
                label: isGridView ? "切換為列表檢視" : "切換為格狀檢視"
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isGridView.toggle()
                }
            }

            toolIconButton(
                systemImage: isMultiSelecting ? "checklist.checked" : "checklist",
                tint: isMultiSelecting ? OleinPalette.primaryAccent : .secondary,
                label: "多選"
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isMultiSelecting.toggle()
                    if !isMultiSelecting {
                        selectedAlbumIDs.removeAll()
                    }
                }
            }

            toolIconButton(
                systemImage: "magnifyingglass",
                tint: .secondary,
                label: "搜尋專輯"
            ) {
                handleSearchTap()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private func toolIconButton(
        systemImage: String,
        tint: Color,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Inline Filter Chips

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

    // MARK: - Content

    @ViewBuilder
    private var contentSection: some View {
        if isLoading && albums.isEmpty {
            ProgressView("載入專輯中…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if albums.isEmpty {
            ScrollView {
                LibraryEmptyStateView(
                    systemImage: "record.circle",
                    title: hasActiveFilter ? "沒有符合條件的專輯" : "尚無專輯",
                    message: hasActiveFilter
                        ? "請調整篩選條件或清除篩選後再試。"
                        : "請前往設定新增媒體源並完成掃描。",
                    buttonTitle: hasActiveFilter ? "清除篩選" : (onOpenSettings != nil ? "前往設定" : nil),
                    action: hasActiveFilter ? {
                        favoriteOnly = false
                        selectedGenre = nil
                    } : onOpenSettings
                )
            }
            .refreshable {
                await env.refreshLibraryAndArtwork()
                await loadAlbums()
            }
        } else if isGridView {
            albumsGrid
        } else {
            albumsList
        }
    }

    private var albumsGrid: some View {
        ScrollView {
            LazyVGrid(columns: threeColumns, alignment: .center, spacing: 18) {
                ForEach(albums) { album in
                    if isMultiSelecting {
                        Button {
                            toggleSelection(album.id)
                        } label: {
                            albumGridCell(album: album, isSelected: selectedAlbumIDs.contains(album.id))
                        }
                        .buttonStyle(.plain)
                    } else {
                        NavigationLink(value: album) {
                            albumGridCell(album: album, isSelected: false)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            albumContextMenu(album)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 118)
        }
        .refreshable {
            await env.refreshLibraryAndArtwork()
            await loadAlbums()
        }
    }

    private func albumGridCell(album: AlbumSummary, isSelected: Bool) -> some View {
        VStack(alignment: .center, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ArtworkImageView(
                    artworkHash: album.effectiveArtworkHash,
                    fallbackTitle: album.title,
                    size: .grid300,
                    cornerRadius: 12
                )
                .aspectRatio(1, contentMode: .fit)

                if isMultiSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isSelected ? OleinPalette.primaryAccent : .white)
                        .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
                        .padding(6)
                } else if album.hasFavoriteTrack {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(OleinPalette.favoriteTint)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(OleinPalette.playBadgeBackground))
                        .shadow(color: Color.black.opacity(0.12), radius: 2, x: 0, y: 1)
                        .padding(6)
                }
            }
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(OleinPalette.primaryAccent, lineWidth: 2.5)
                }
            }

            Text(LibraryFormatters.safeAlbumTitle(album.title))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)

            Text(LibraryFormatters.safeAlbumArtist(album.albumArtist))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var albumsList: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(albums) { album in
                    if isMultiSelecting {
                        Button {
                            toggleSelection(album.id)
                        } label: {
                            albumListRow(album: album, isSelected: selectedAlbumIDs.contains(album.id))
                        }
                        .buttonStyle(.plain)
                    } else {
                        NavigationLink(value: album) {
                            albumListRow(album: album, isSelected: false)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 118)
        }
        .refreshable {
            await env.refreshLibraryAndArtwork()
            await loadAlbums()
        }
    }

    private func albumListRow(album: AlbumSummary, isSelected: Bool) -> some View {
        HStack(spacing: 12) {
            if isMultiSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(isSelected ? OleinPalette.primaryAccent : .secondary)
                    .frame(width: 24)
            }

            ArtworkImageView(
                artworkHash: album.effectiveArtworkHash,
                fallbackTitle: album.title,
                size: .grid300,
                cornerRadius: OleinRadius.small
            )
            .frame(width: 54, height: 54)

            VStack(alignment: .leading, spacing: 3) {
                Text(LibraryFormatters.safeAlbumTitle(album.title))
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Text(LibraryFormatters.safeAlbumArtist(album.albumArtist))
                    if let year = album.year, year > 0 {
                        Text("• \(String(year))")
                    }
                    Text("• \(album.trackCount) 首")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 6)

            if album.hasFavoriteTrack {
                Image(systemName: "heart.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(OleinPalette.favoriteTint)
            }

            if !isMultiSelecting {
                Menu {
                    albumContextMenu(album)
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 42)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(isSelected ? OleinPalette.tabSelectedPill.opacity(0.55) : Color.clear)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func albumContextMenu(_ album: AlbumSummary) -> some View {
        Button {
            Task {
                let tracks = await env.tracks(inAlbum: album.id)
                await env.play(tracks: tracks, startIndex: 0)
            }
        } label: {
            Label("播放專輯", systemImage: "play.fill")
        }
        Button {
            Task {
                let tracks = await env.tracks(inAlbum: album.id)
                guard !tracks.isEmpty else { return }
                let startIndex = Int.random(in: 0..<tracks.count)
                await env.play(tracks: tracks, startIndex: startIndex, shuffleMode: .queue)
            }
        } label: {
            Label("隨機播放", systemImage: "shuffle")
        }
        Button {
            Task {
                let tracks = await env.tracks(inAlbum: album.id)
                guard !tracks.isEmpty else { return }
                env.playerEngine.queue.playNext(tracks)
                showToast("已將《\(album.title)》加入下一首")
            }
        } label: {
            Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button {
            Task {
                let tracks = await env.tracks(inAlbum: album.id)
                guard !tracks.isEmpty else { return }
                env.enqueue(tracks)
                showToast("已將《\(album.title)》加入佇列")
            }
        } label: {
            Label("加入佇列", systemImage: "text.line.last.and.arrowtriangle.forward")
        }
        Button {
            Task {
                let tracks = await env.tracks(inAlbum: album.id)
                guard !tracks.isEmpty else { return }
                let title = LibraryFormatters.safeAlbumTitle(album.title)
                batchPlaylistTarget = PlaylistBatchTarget(
                    title: title,
                    subtitle: LibraryFormatters.safeAlbumArtist(album.albumArtist),
                    tracks: tracks,
                    suggestedPlaylistName: title,
                    artworkHash: album.effectiveArtworkHash
                )
            }
        } label: {
            Label("加入播放清單", systemImage: "music.note.list")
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
        if selectedAlbumIDs.contains(id) {
            selectedAlbumIDs.remove(id)
        } else {
            selectedAlbumIDs.insert(id)
        }
    }

    private enum BatchAction {
        case play, playNext, enqueue, addToPlaylist
    }

    private func performMultiSelectAction(_ action: BatchAction) {
        let selectedAlbums = albums.filter { selectedAlbumIDs.contains($0.id) }
        guard !selectedAlbums.isEmpty else { return }
        Task {
            var collected: [Track] = []
            for album in selectedAlbums {
                let tracks = await env.tracks(inAlbum: album.id)
                collected.append(contentsOf: tracks)
            }
            guard !collected.isEmpty else { return }
            switch action {
            case .play:
                await env.play(tracks: collected, startIndex: 0)
            case .playNext:
                env.playerEngine.queue.playNext(collected)
                showToast("已將 \(collected.count) 首加入下一首")
            case .enqueue:
                env.enqueue(collected)
                showToast("已將 \(collected.count) 首加入佇列")
            case .addToPlaylist:
                let first = selectedAlbums.first
                let title = selectedAlbums.count == 1
                    ? LibraryFormatters.safeAlbumTitle(first?.title)
                    : "已選 \(selectedAlbums.count) 張專輯"
                let subtitle = selectedAlbums.count == 1
                    ? LibraryFormatters.safeAlbumArtist(first?.albumArtist)
                    : nil
                batchPlaylistTarget = PlaylistBatchTarget(
                    title: title,
                    subtitle: subtitle,
                    tracks: collected,
                    suggestedPlaylistName: selectedAlbums.count == 1 ? title : nil,
                    artworkHash: first?.effectiveArtworkHash
                )
            }
            isMultiSelecting = false
            selectedAlbumIDs.removeAll()
        }
    }

    private func loadAlbums() async {
        isLoading = true
        async let fetchedAlbums = env.allAlbums(
            sort: sortOption,
            ascending: sortAscending,
            genre: selectedGenre,
            favoriteOnly: favoriteOnly
        )
        async let fetchedGenres = env.allGenres()
        albums = await fetchedAlbums
        genres = await fetchedGenres
        isLoading = false
    }

    private func playAll(shuffled: Bool) {
        Task {
            let tracks = await env.songs(
                sort: .album,
                ascending: true,
                favoriteOnly: favoriteOnly,
                genre: selectedGenre
            )
            guard !tracks.isEmpty else { return }
            let startIndex = shuffled ? Int.random(in: 0..<tracks.count) : 0
            await env.play(tracks: tracks, startIndex: startIndex, shuffleMode: shuffled ? .queue : .off)
        }
    }

    private func playNextAll() {
        Task {
            let tracks = await env.songs(
                sort: .album,
                ascending: true,
                favoriteOnly: favoriteOnly,
                genre: selectedGenre,
                limit: 200
            )
            guard !tracks.isEmpty else { return }
            env.playerEngine.queue.playNext(tracks)
            showToast("已將 \(tracks.count) 首加入下一首")
        }
    }

    private func enqueueAll() {
        Task {
            let tracks = await env.songs(
                sort: .album,
                ascending: true,
                favoriteOnly: favoriteOnly,
                genre: selectedGenre,
                limit: 200
            )
            guard !tracks.isEmpty else { return }
            env.enqueue(tracks)
            showToast("已將 \(tracks.count) 首加入佇列")
        }
    }

    private func playMix() {
        Task {
            let tracks = await env.randomTracks(limit: 50)
            guard !tracks.isEmpty else { return }
            await env.play(tracks: tracks, startIndex: 0)
            showToast("已開始隨機專輯混音")
        }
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

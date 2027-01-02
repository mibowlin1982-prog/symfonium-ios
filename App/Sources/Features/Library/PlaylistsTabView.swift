import AudioEngine
import Core
import Indexer
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct ManagedPlaylistShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ManagedActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Primary `播放清單` tab view for Olein Player.
/// Provides full Spotify-style playlist management: create, edit name/description,
/// save current queue as a playlist, browse & add/remove songs, delete, and export
/// as `.m3u8` or `.json`, plus one-tap access to the active playback queue.
public struct PlaylistsTabView: View {
    @Environment(AppEnvironment.self) private var env

    public var onOpenSettings: (() -> Void)?
    public var onOpenSearch: (() -> Void)?
    public var onOpenCast: (() -> Void)?

    @State private var playlists: [Playlist] = []
    @State private var coverHashByPlaylistID: [UUID: String] = [:]
    @State private var isLoading = true
    @State private var searchQuery = ""

    @State private var isShowingCreateSheet = false
    @State private var createInitialTracks: [Track] = []
    @State private var createSheetTitle = "新增播放清單"
    @State private var editingPlaylist: Playlist?
    @State private var deleteTarget: Playlist?
    @State private var shareItem: ManagedPlaylistShareItem?
    @State private var isPresentingSearch = false
    @State private var isShowingQueueSheet = false
    @State private var isImportingPlaylist = false
    @State private var importAlertTitle = ""
    @State private var importAlertMessage = ""
    @State private var isShowingImportAlert = false
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    public init(
        onOpenSettings: (() -> Void)? = nil,
        onOpenSearch: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil
    ) {
        self.onOpenSettings = onOpenSettings
        self.onOpenSearch = onOpenSearch
        self.onOpenCast = onOpenCast
    }

    private var filteredPlaylists: [Playlist] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return playlists }
        return playlists.filter { playlist in
            if playlist.name.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            if let desc = playlist.description, desc.localizedCaseInsensitiveContains(trimmed) {
                return true
            }
            return false
        }
    }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    TopActionBar(
                        title: "播放清單",
                        systemImage: "music.note.list",
                        onFilter: nil,
                        onCast: onOpenCast,
                        onSearch: {
                            if let onOpenSearch {
                                onOpenSearch()
                            } else {
                                isPresentingSearch = true
                            }
                        },
                        onSettings: onOpenSettings
                    )

                    managementActionBar

                    if !playlists.isEmpty {
                        playlistSearchBar
                    }

                    contentArea
                }
                .background(OleinPalette.background.ignoresSafeArea())

                if let toastMessage {
                    LibraryToastBanner(message: toastMessage)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Playlist.self) { playlist in
                PlaylistDetailView(
                    initialPlaylist: playlist,
                    onOpenCast: onOpenCast,
                    onOpenSettings: onOpenSettings
                )
            }
            .task(id: env.libraryVersion) {
                await reloadPlaylists()
            }
            .onDisappear {
                toastTask?.cancel()
            }
            .sheet(isPresented: $isPresentingSearch) {
                SearchView(onDismiss: { isPresentingSearch = false })
            }
            .sheet(isPresented: $isShowingQueueSheet) {
                QueueTabView(
                    onOpenSettings: onOpenSettings,
                    onOpenSearch: onOpenSearch,
                    onOpenCast: onOpenCast
                )
            }
            .sheet(isPresented: $isShowingCreateSheet) {
                PlaylistEditorSheet(
                    title: createSheetTitle,
                    initialName: "",
                    initialDescription: "",
                    confirmButtonTitle: createInitialTracks.isEmpty ? "建立" : "儲存佇列（\(createInitialTracks.count) 首）"
                ) { name, description in
                    let created = try await env.createPlaylist(
                        name: name,
                        description: description,
                        trackIDs: createInitialTracks.map(\.id)
                    )
                    await reloadPlaylists()
                    if createInitialTracks.isEmpty {
                        showToast("已建立「\(created.name)」")
                    } else {
                        showToast("已將佇列存為「\(created.name)」（\(created.trackCount) 首）")
                    }
                }
            }
            .sheet(item: $editingPlaylist) { target in
                PlaylistEditorSheet(
                    title: "編輯播放清單",
                    initialName: target.name,
                    initialDescription: target.description ?? "",
                    confirmButtonTitle: "儲存"
                ) { name, description in
                    _ = try await env.updatePlaylist(
                        id: target.id,
                        name: name,
                        description: description
                    )
                    await reloadPlaylists()
                    showToast("已更新「\(name)」")
                }
            }
            .sheet(item: $shareItem) { item in
                ManagedActivityShareSheet(url: item.url)
                    .presentationDetents([.medium, .large])
            }
            .alert("刪除播放清單？", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            )) {
                Button("取消", role: .cancel) {
                    deleteTarget = nil
                }
                Button("刪除", role: .destructive) {
                    if let target = deleteTarget {
                        Task { await deletePlaylist(target) }
                    }
                    deleteTarget = nil
                }
            } message: {
                if let target = deleteTarget {
                    Text("確定要刪除「\(target.name)」嗎？此操作不會刪除媒體庫中的歌曲檔案。")
                }
            }
            .fileImporter(
                isPresented: $isImportingPlaylist,
                allowedContentTypes: [
                    .json,
                    UTType(filenameExtension: "m3u8") ?? .plainText,
                    UTType(filenameExtension: "m3u") ?? .plainText,
                    .plainText
                ],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task {
                        do {
                            let imported = try await env.importPlaylist(from: url)
                            await reloadPlaylists()
                            importAlertTitle = "匯入完成"
                            if imported.missingCount > 0 {
                                importAlertMessage = "已匯入「\(imported.playlist.name)」：成功匹配 \(imported.matchedCount) 首歌曲，未找到 \(imported.missingCount) 首。"
                            } else {
                                importAlertMessage = "已匯入「\(imported.playlist.name)」：成功匹配 \(imported.matchedCount) 首歌曲。"
                            }
                        } catch {
                            importAlertTitle = "匯入失敗"
                            importAlertMessage = error.localizedDescription
                        }
                        isShowingImportAlert = true
                    }
                case .failure(let error):
                    importAlertTitle = "無法開啟檔案"
                    importAlertMessage = error.localizedDescription
                    isShowingImportAlert = true
                }
            }
            .alert(importAlertTitle, isPresented: $isShowingImportAlert) {
                Button("確定", role: .cancel) {}
            } message: {
                Text(importAlertMessage)
            }
        }
    }

    // MARK: - Header Actions & Search

    private var managementActionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    createSheetTitle = "新增播放清單"
                    createInitialTracks = []
                    isShowingCreateSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .bold))
                        Text("新增播放清單")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(OleinPalette.quickActionForeground)
                    .padding(.horizontal, 14)
                    .frame(height: 36)
                    .background(OleinPalette.quickActionFill, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    isImportingPlaylist = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 13, weight: .semibold))
                        Text("匯入")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 13)
                    .frame(height: 36)
                    .background(OleinPalette.surfaceElevated, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)

                if !env.playerEngine.queue.isEmpty {
                    Button {
                        createSheetTitle = "將佇列存為播放清單"
                        createInitialTracks = env.playerEngine.queue.items.map(\.track)
                        isShowingCreateSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 13, weight: .semibold))
                            Text("儲存佇列")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 13)
                        .frame(height: 36)
                        .background(OleinPalette.surfaceElevated, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7)
                        )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    isShowingQueueSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "list.bullet.indent")
                            .font(.system(size: 13, weight: .semibold))
                        Text(env.playerEngine.queue.isEmpty ? "佇列" : "佇列 (\(env.playerEngine.queue.count))")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 13)
                    .frame(height: 36)
                    .background(OleinPalette.surface, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private var playlistSearchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)

            TextField("搜尋播放清單", text: $searchQuery)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline)
                .foregroundStyle(.primary)

            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜尋")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(OleinPalette.surface, in: RoundedRectangle(cornerRadius: OleinRadius.tile, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    // MARK: - Main Content

    @ViewBuilder
    private var contentArea: some View {
        if isLoading {
            Spacer()
            ProgressView()
                .tint(OleinPalette.primaryAccent)
            Spacer()
        } else if playlists.isEmpty {
            ScrollView {
                LibraryEmptyStateView(
                    systemImage: "music.note.list",
                    title: "尚未建立播放清單",
                    message: "點擊「新增播放清單」整理喜愛的歌曲，也可在播放畫面將歌曲或佇列存成清單，並隨時匯出 M3U8 或 JSON。",
                    buttonTitle: "建立第一個播放清單",
                    action: {
                        createSheetTitle = "新增播放清單"
                        createInitialTracks = []
                        isShowingCreateSheet = true
                    }
                )
            }
            .refreshable {
                await reloadPlaylists()
            }
            .contentMargins(.bottom, 120, for: .scrollContent)
        } else if filteredPlaylists.isEmpty {
            LibraryEmptyStateView(
                systemImage: "magnifyingglass",
                title: "找不到符合的播放清單",
                message: "沒有符合「\(searchQuery)」的播放清單。",
                buttonTitle: "清除篩選",
                action: { searchQuery = "" }
            )
        } else {
            List {
                ForEach(filteredPlaylists) { playlist in
                    playlistRow(playlist)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(Color.primary.opacity(0.08))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteTarget = playlist
                            } label: {
                                Label("刪除", systemImage: "trash")
                            }
                            Button {
                                editingPlaylist = playlist
                            } label: {
                                Label("編輯", systemImage: "pencil")
                            }
                            .tint(OleinPalette.primaryAccent)
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .refreshable {
                await reloadPlaylists()
            }
            .contentMargins(.bottom, 120, for: .scrollContent)
        }
    }

    private func playlistRow(_ playlist: Playlist) -> some View {
        HStack(spacing: 12) {
            NavigationLink(value: playlist) {
                HStack(spacing: 12) {
                    playlistCover(for: playlist, size: 54)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(playlist.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text("\(playlist.trackCount) 首歌曲 • \(LibraryFormatters.totalDuration(playlist.totalDuration))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if let desc = playlist.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !desc.isEmpty {
                            Text(desc)
                                .font(.caption2)
                                .foregroundStyle(.secondary.opacity(0.85))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Task { await playPlaylist(playlist, shuffle: false) }
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(playlist.trackCount > 0 ? OleinPalette.quickActionForeground : .secondary)
                    .frame(width: 34, height: 34)
                    .background(
                        Circle().fill(
                            playlist.trackCount > 0
                                ? OleinPalette.quickActionFill
                                : OleinPalette.surface
                        )
                    )
            }
            .buttonStyle(.plain)
            .disabled(playlist.trackCount == 0)
            .accessibilityLabel("播放 \(playlist.name)")

            Menu {
                Button {
                    Task { await playPlaylist(playlist, shuffle: false) }
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                }
                .disabled(playlist.trackCount == 0)

                Button {
                    Task { await playPlaylist(playlist, shuffle: true) }
                } label: {
                    Label("隨機播放", systemImage: "shuffle")
                }
                .disabled(playlist.trackCount == 0)

                Divider()

                Button {
                    editingPlaylist = playlist
                } label: {
                    Label("編輯名稱與描述", systemImage: "pencil")
                }

                Button {
                    Task { await exportPlaylist(playlist, format: .m3u8) }
                } label: {
                    Label("匯出 M3U8", systemImage: "square.and.arrow.up")
                }
                .disabled(playlist.trackCount == 0)

                Button {
                    Task { await exportPlaylist(playlist, format: .json) }
                } label: {
                    Label("匯出 JSON", systemImage: "curlybraces")
                }
                .disabled(playlist.trackCount == 0)

                Divider()

                Button(role: .destructive) {
                    deleteTarget = playlist
                } label: {
                    Label("刪除播放清單", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 42)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(playlist.name) 更多選項")
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func playlistCover(for playlist: Playlist, size: CGFloat) -> some View {
        if let hash = coverHashByPlaylistID[playlist.id] {
            ArtworkImageView(
                artworkHash: hash,
                fallbackTitle: playlist.name,
                size: .grid300,
                cornerRadius: OleinRadius.small
            )
            .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: OleinRadius.small, style: .continuous)
                    .fill(OleinPalette.surfaceElevated)
                Image(systemName: "music.note.list")
                    .font(.system(size: size * 0.4, weight: .semibold))
                    .foregroundStyle(playlist.trackCount > 0 ? OleinPalette.primaryAccent : .secondary)
            }
            .frame(width: size, height: size)
        }
    }

    // MARK: - Actions

    private func reloadPlaylists() async {
        let fetched = await env.allPlaylists()
        var hashes: [UUID: String] = [:]
        for playlist in fetched where playlist.trackCount > 0 {
            let tracks = await env.tracks(inPlaylist: playlist.id)
            if let first = tracks.first {
                hashes[playlist.id] = env.effectiveArtworkHash(for: first)
            }
        }
        playlists = fetched
        coverHashByPlaylistID = hashes
        isLoading = false
    }

    private func playPlaylist(_ playlist: Playlist, shuffle: Bool) async {
        let tracks = await env.tracks(inPlaylist: playlist.id)
        guard !tracks.isEmpty else {
            showToast("「\(playlist.name)」內尚未加入歌曲")
            return
        }
        let startIndex = shuffle ? Int.random(in: 0..<tracks.count) : 0
        await env.play(tracks: tracks, startIndex: startIndex, shuffleMode: shuffle ? .queue : .off)
        showToast(shuffle ? "隨機播放「\(playlist.name)」" : "正在播放「\(playlist.name)」")
    }

    private func deletePlaylist(_ playlist: Playlist) async {
        do {
            try await env.deletePlaylist(id: playlist.id)
            await reloadPlaylists()
            showToast("已刪除「\(playlist.name)」")
        } catch {
            showToast("刪除失敗：\(error.localizedDescription)")
        }
    }

    private func exportPlaylist(_ playlist: Playlist, format: PlaylistExportFormat) async {
        let tracks = await env.tracks(inPlaylist: playlist.id)
        guard !tracks.isEmpty else {
            showToast("「\(playlist.name)」內沒有曲目可匯出")
            return
        }
        do {
            let url = try PlaylistExporter.writeTemporaryFile(
                playlist: playlist,
                tracks: tracks,
                format: format
            )
            shareItem = ManagedPlaylistShareItem(url: url)
        } catch {
            showToast("匯出失敗：\(error.localizedDescription)")
        }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = message
        }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                toastMessage = nil
            }
        }
    }
}

// MARK: - Playlist Detail View

/// Detail management view for a single playlist: play/shuffle, add tracks from library,
/// swipe-to-remove tracks, edit metadata, export M3U8/JSON, and delete.
public struct PlaylistDetailView: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss

    private let playlistID: UUID
    public var onOpenCast: (() -> Void)?
    public var onOpenSettings: (() -> Void)?

    @State private var playlist: Playlist
    @State private var tracks: [Track] = []
    @State private var isLoading = true

    @State private var isShowingAddTracks = false
    @State private var isShowingEditSheet = false
    @State private var isShowingDeleteAlert = false
    @State private var editMode: EditMode = .inactive
    @State private var shareItem: ManagedPlaylistShareItem?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    public init(
        initialPlaylist: Playlist,
        onOpenCast: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.playlistID = initialPlaylist.id
        self._playlist = State(initialValue: initialPlaylist)
        self.onOpenCast = onOpenCast
        self.onOpenSettings = onOpenSettings
    }

    private var coverHash: String? {
        tracks.first.map { env.effectiveArtworkHash(for: $0) }
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if isLoading {
                    Spacer()
                    ProgressView()
                        .tint(OleinPalette.primaryAccent)
                    Spacer()
                } else {
                    List {
                        Section {
                            headerView
                                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 12, trailing: 16))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }

                        if tracks.isEmpty {
                            Section {
                                LibraryEmptyStateView(
                                    systemImage: "music.note",
                                    title: "播放清單目前是空的",
                                    message: "點擊「新增歌曲」從媒體庫加入曲目，或在播放畫面點擊「播放清單」加入。",
                                    buttonTitle: "新增歌曲",
                                    action: { isShowingAddTracks = true }
                                )
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                            }
                        } else {
                            Section {
                                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                                    LibraryTrackRow(
                                        track: track,
                                        artworkHash: env.effectiveArtworkHash(for: track),
                                        trackNumber: index + 1,
                                        showArtwork: true,
                                        showAlbumInSubtitle: true,
                                        isCurrentlyPlaying: env.playerEngine.currentTrack?.id == track.id,
                                        onTap: {
                                            guard editMode != .active else { return }
                                            Task { await env.play(tracks: tracks, startIndex: index) }
                                        },
                                        onToggleFavorite: {
                                            Task {
                                                _ = await env.toggleFavorite(for: track)
                                                await reload()
                                            }
                                        },
                                        onPlayNext: {
                                            env.playNext(track)
                                            showToast("已設為下一首播放")
                                        },
                                        onAddToQueue: {
                                            env.enqueue([track])
                                            showToast("已加入佇列")
                                        }
                                    )
                                    .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                                    .listRowBackground(Color.clear)
                                    .listRowSeparatorTint(Color.primary.opacity(0.08))
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            Task { await removeTrack(track) }
                                        } label: {
                                            Label("移除", systemImage: "minus.circle")
                                        }
                                    }
                                }
                                .onMove(perform: moveTracks)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .environment(\.editMode, $editMode)
                    .refreshable {
                        await reload()
                    }
                    .contentMargins(.bottom, 120, for: .scrollContent)
                }
            }
            .background(OleinPalette.background.ignoresSafeArea())

            if let toastMessage {
                LibraryToastBanner(message: toastMessage)
            }
        }
        .navigationTitle(playlist.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if tracks.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editMode == .active ? "完成" : "排序") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            editMode = (editMode == .active) ? .inactive : .active
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        isShowingAddTracks = true
                    } label: {
                        Label("新增歌曲", systemImage: "plus")
                    }

                    if tracks.count > 1 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                editMode = (editMode == .active) ? .inactive : .active
                            }
                        } label: {
                            Label(
                                editMode == .active ? "完成排序" : "調整歌曲順序",
                                systemImage: "arrow.up.arrow.down"
                            )
                        }
                    }

                    Button {
                        isShowingEditSheet = true
                    } label: {
                        Label("編輯名稱與描述", systemImage: "pencil")
                    }

                    Divider()

                    Button {
                        export(format: .m3u8)
                    } label: {
                        Label("匯出 M3U8", systemImage: "square.and.arrow.up")
                    }
                    .disabled(tracks.isEmpty)

                    Button {
                        export(format: .json)
                    } label: {
                        Label("匯出 JSON", systemImage: "curlybraces")
                    }
                    .disabled(tracks.isEmpty)

                    Divider()

                    Button(role: .destructive) {
                        isShowingDeleteAlert = true
                    } label: {
                        Label("刪除播放清單", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                }
                .accessibilityLabel("播放清單選項")
            }
        }
        .task(id: env.libraryVersion) {
            await reload()
        }
        .onDisappear {
            toastTask?.cancel()
        }
        .sheet(isPresented: $isShowingAddTracks) {
            AddTracksToPlaylistSheet(
                playlistID: playlistID,
                playlistName: playlist.name,
                initialExistingTrackIDs: Set(tracks.map(\.id))
            ) { addedCount in
                await reload()
                if addedCount > 0 {
                    showToast("已加入 \(addedCount) 首歌曲")
                }
            }
        }
        .sheet(isPresented: $isShowingEditSheet) {
            PlaylistEditorSheet(
                title: "編輯播放清單",
                initialName: playlist.name,
                initialDescription: playlist.description ?? "",
                confirmButtonTitle: "儲存"
            ) { name, description in
                let updated = try await env.updatePlaylist(
                    id: playlistID,
                    name: name,
                    description: description
                )
                playlist = updated
                showToast("已更新「\(updated.name)」")
            }
        }
        .sheet(item: $shareItem) { item in
            ManagedActivityShareSheet(url: item.url)
                .presentationDetents([.medium, .large])
        }
        .alert("刪除播放清單？", isPresented: $isShowingDeleteAlert) {
            Button("取消", role: .cancel) {}
            Button("刪除", role: .destructive) {
                Task {
                    do {
                        try await env.deletePlaylist(id: playlistID)
                        dismiss()
                    } catch {
                        showToast("刪除失敗：\(error.localizedDescription)")
                    }
                }
            }
        } message: {
            Text("確定要刪除「\(playlist.name)」嗎？此操作不會刪除媒體庫中的歌曲檔案。")
        }
    }

    private var headerView: some View {
        VStack(spacing: 14) {
            Group {
                if let hash = coverHash {
                    ArtworkImageView(
                        artworkHash: hash,
                        fallbackTitle: playlist.name,
                        size: .grid300,
                        cornerRadius: OleinRadius.card
                    )
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: OleinRadius.card, style: .continuous)
                            .fill(OleinPalette.surfaceElevated)
                        Image(systemName: "music.note.list")
                            .font(.system(size: 52, weight: .semibold))
                            .foregroundStyle(OleinPalette.primaryAccent)
                    }
                }
            }
            .frame(width: 168, height: 168)
            .shadow(color: OleinPalette.mediumShadowColor, radius: 14, y: 6)

            VStack(spacing: 6) {
                Text(playlist.name)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                if let desc = playlist.description?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !desc.isEmpty {
                    Text(desc)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                Text("\(tracks.count) 首歌曲 • \(LibraryFormatters.totalDuration(tracks.reduce(0) { $0 + max(0, $1.duration) }))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    guard !tracks.isEmpty else { return }
                    Task { await env.play(tracks: tracks, startIndex: 0, shuffleMode: .off) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 14, weight: .bold))
                        Text("播放")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(OleinPalette.quickActionForeground)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(
                        tracks.isEmpty
                            ? OleinPalette.quickActionFill.opacity(0.42)
                            : OleinPalette.quickActionFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)

                Button {
                    guard !tracks.isEmpty else { return }
                    let startIndex = Int.random(in: 0..<tracks.count)
                    Task { await env.play(tracks: tracks, startIndex: startIndex, shuffleMode: .queue) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "shuffle")
                            .font(.system(size: 14, weight: .bold))
                        Text("隨機播放")
                            .font(.subheadline.weight(.bold))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(OleinPalette.surfaceElevated, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)
            }

            HStack(spacing: 10) {
                detailActionPill(title: "新增歌曲", systemImage: "plus") {
                    isShowingAddTracks = true
                }
                detailActionPill(title: "匯出 M3U8", systemImage: "square.and.arrow.up", disabled: tracks.isEmpty) {
                    export(format: .m3u8)
                }
                detailActionPill(title: "匯出 JSON", systemImage: "curlybraces", disabled: tracks.isEmpty) {
                    export(format: .json)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func detailActionPill(
        title: String,
        systemImage: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(disabled ? .secondary : .primary)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(OleinPalette.surface, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private func reload() async {
        let fetchedTracks = await env.tracks(inPlaylist: playlistID)
        let refreshedList = await env.allPlaylists()
        if let updated = refreshedList.first(where: { $0.id == playlistID }) {
            playlist = updated
        }
        tracks = fetchedTracks
        isLoading = false
    }

    private func removeTrack(_ track: Track) async {
        do {
            try await env.removeTrack(trackID: track.id, fromPlaylist: playlistID)
            await reload()
            showToast("已從「\(playlist.name)」移除")
        } catch {
            showToast("移除失敗：\(error.localizedDescription)")
        }
    }

    private func moveTracks(from source: IndexSet, to destination: Int) {
        let previousTracks = tracks
        tracks.move(fromOffsets: source, toOffset: destination)
        let orderedIDs = tracks.map(\.id)
        Task {
            do {
                try await env.reorderTracks(inPlaylist: playlistID, orderedTrackIDs: orderedIDs)
                showToast("已更新歌曲順序")
            } catch {
                tracks = previousTracks
                showToast("更新順序失敗：\(error.localizedDescription)")
            }
        }
    }

    private func export(format: PlaylistExportFormat) {
        guard !tracks.isEmpty else {
            showToast("沒有曲目可匯出")
            return
        }
        do {
            let url = try PlaylistExporter.writeTemporaryFile(
                playlist: playlist,
                tracks: tracks,
                format: format
            )
            shareItem = ManagedPlaylistShareItem(url: url)
        } catch {
            showToast("匯出失敗：\(error.localizedDescription)")
        }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = message
        }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                toastMessage = nil
            }
        }
    }
}

// MARK: - Playlist Editor Sheet

private struct PlaylistEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let confirmButtonTitle: String
    let onSubmit: (String, String?) async throws -> Void

    @State private var name: String
    @State private var descriptionText: String
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(
        title: String,
        initialName: String,
        initialDescription: String,
        confirmButtonTitle: String,
        onSubmit: @escaping (String, String?) async throws -> Void
    ) {
        self.title = title
        self.confirmButtonTitle = confirmButtonTitle
        self.onSubmit = onSubmit
        self._name = State(initialValue: initialName)
        self._descriptionText = State(initialValue: initialDescription)
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSaving
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                VStack(spacing: 12) {
                    TextField("播放清單名稱", text: $name)
                        .textInputAutocapitalization(.never)
                        .font(.body.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(OleinPalette.surfaceElevated, in: RoundedRectangle(cornerRadius: OleinRadius.tile, style: .continuous))

                    TextField("描述（選填）", text: $descriptionText, axis: .vertical)
                        .lineLimit(2...4)
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(OleinPalette.surfaceElevated, in: RoundedRectangle(cornerRadius: OleinRadius.tile, style: .continuous))
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(OleinPalette.semanticNegative)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Button {
                    Task { await save() }
                } label: {
                    Text(isSaving ? "儲存中…" : confirmButtonTitle)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(OleinPalette.quickActionForeground)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(
                            canSubmit ? OleinPalette.quickActionFill : OleinPalette.quickActionFill.opacity(0.42),
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)

                Spacer()
            }
            .padding(16)
            .background(OleinPalette.background.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func save() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "請輸入播放清單名稱"
            return
        }
        let trimmedDesc = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSaving = true
        errorMessage = nil
        do {
            try await onSubmit(trimmedName, trimmedDesc.isEmpty ? nil : trimmedDesc)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isSaving = false
        }
    }
}

// MARK: - Add Tracks Sheet

private struct AddTracksToPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env

    let playlistID: UUID
    let playlistName: String
    let onFinish: (Int) async -> Void

    @State private var existingTrackIDs: Set<UUID>
    @State private var query = ""
    @State private var candidates: [Track] = []
    @State private var isLoading = true
    @State private var addedCount = 0

    init(
        playlistID: UUID,
        playlistName: String,
        initialExistingTrackIDs: Set<UUID>,
        onFinish: @escaping (Int) async -> Void
    ) {
        self.playlistID = playlistID
        self.playlistName = playlistName
        self._existingTrackIDs = State(initialValue: initialExistingTrackIDs)
        self.onFinish = onFinish
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜尋歌曲或演出者", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(OleinPalette.surfaceElevated, in: RoundedRectangle(cornerRadius: OleinRadius.tile, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if isLoading {
                    Spacer()
                    ProgressView()
                        .tint(OleinPalette.primaryAccent)
                    Spacer()
                } else if candidates.isEmpty {
                    LibraryEmptyStateView(
                        systemImage: "magnifyingglass",
                        title: "找不到符合的歌曲",
                        message: "試著輸入其他歌名或演出者關鍵字。"
                    )
                } else {
                    List {
                        ForEach(candidates) { track in
                            let alreadyAdded = existingTrackIDs.contains(track.id)
                            Button {
                                guard !alreadyAdded else { return }
                                Task { await add(track) }
                            } label: {
                                HStack(spacing: 12) {
                                    ArtworkImageView(
                                        artworkHash: env.effectiveArtworkHash(for: track),
                                        fallbackTitle: track.albumTitle ?? track.title,
                                        size: .grid300,
                                        cornerRadius: OleinRadius.small
                                    )
                                    .frame(width: 44, height: 44)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(LibraryFormatters.safeTrackTitle(track))
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(LibraryFormatters.safeArtistName(track))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 6)

                                    Image(systemName: alreadyAdded ? "checkmark.circle.fill" : "plus.circle")
                                        .font(.system(size: 20, weight: .semibold))
                                        .foregroundStyle(alreadyAdded ? OleinPalette.primaryAccent : .secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Color.clear)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(OleinPalette.background.ignoresSafeArea())
            .navigationTitle("新增至「\(playlistName)」")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Task {
                            await onFinish(addedCount)
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
            .task(id: query) {
                await loadCandidates()
            }
        }
    }

    private func loadCandidates() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            candidates = await env.songs(sort: .addedDate, ascending: false, limit: 80)
        } else {
            let results = await env.search(query: trimmed, limit: 80)
            candidates = results.tracks
        }
        isLoading = false
    }

    private func add(_ track: Track) async {
        do {
            let added = try await env.addTrack(track, toPlaylist: playlistID)
            if added {
                existingTrackIDs.insert(track.id)
                addedCount += 1
            }
        } catch {
            AppLogger.shared.error("Playlists", "Failed to add track to playlist: \(error.localizedDescription)")
        }
    }
}

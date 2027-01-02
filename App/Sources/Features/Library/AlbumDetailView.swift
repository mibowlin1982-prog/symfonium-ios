import AudioEngine
import Core
import Indexer
import SwiftUI

/// Detailed album screen with large rounded artwork, play/shuffle/queue/favorite controls,
/// and a disc-grouped track list.
public struct AlbumDetailView: View {
    @Environment(AppEnvironment.self) private var env

    public let album: AlbumSummary

    @State private var tracks: [Track] = []
    @State private var isLoading: Bool = true
    @State private var toastMessage: String?
    @State private var playlistPickerTrack: Track?
    @State private var batchPlaylistTarget: PlaylistBatchTarget?
    @State private var isMultiSelecting: Bool = false
    @State private var selectedTrackIDs: Set<UUID> = []
    @State private var selectionBarOwnerID = UUID()

    public init(album: AlbumSummary) {
        self.album = album
    }

    public init(album: Album) {
        self.album = AlbumSummary(
            id: album.id,
            title: album.title,
            albumArtist: album.albumArtist,
            artistID: album.artistID,
            year: album.year,
            genre: album.genre,
            trackCount: album.trackCount,
            totalDuration: album.totalDuration,
            artworkHash: album.artworkHash,
            addedAt: album.addedAt
        )
    }

    private var hasAnyFavorite: Bool {
        tracks.contains(where: \.isFavorite)
    }

    private var groupedByDisc: [(disc: Int, items: [(index: Int, track: Track)])] {
        var groups: [Int: [(index: Int, track: Track)]] = [:]
        for (idx, track) in tracks.enumerated() {
            let disc = max(1, track.discNumber ?? 1)
            groups[disc, default: []].append((index: idx, track: track))
        }
        return groups.keys.sorted().map { disc in
            (disc: disc, items: groups[disc] ?? [])
        }
    }

    private var isMultiDisc: Bool {
        groupedByDisc.count > 1
    }

    private var displayArtist: String {
        LibraryFormatters.safeAlbumArtist(album.albumArtist)
    }

    private var displayTitle: String {
        LibraryFormatters.safeAlbumTitle(album.title)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    headerSection
                    controlsSection
                        .padding(.top, 18)
                        .padding(.bottom, 14)

                    if isLoading && tracks.isEmpty {
                        ProgressView("載入曲目中…")
                            .padding(.vertical, 40)
                    } else if tracks.isEmpty {
                        LibraryEmptyStateView(
                            systemImage: "music.note",
                            title: "尚無曲目",
                            message: "此專輯目前沒有已索引的音樂檔案。"
                        )
                    } else {
                        trackListSection
                    }
                }
                .padding(.bottom, 118)
            }
            .background(OleinPalette.background.ignoresSafeArea())

            if let toastMessage {
                LibraryToastBanner(message: toastMessage)
            }
        }
        .onDisappear {
            env.clearTrackSelectionBar(ownerID: selectionBarOwnerID)
        }
        .onChange(of: tracks.count) { _, _ in
            if isMultiSelecting {
                syncSelectionBar()
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        playAlbum(shuffled: false)
                    } label: {
                        Label("全部播放", systemImage: "play.fill")
                    }
                    Button {
                        playAlbum(shuffled: true)
                    } label: {
                        Label("隨機播放", systemImage: "shuffle")
                    }
                    Button {
                        playNextAlbum()
                    } label: {
                        Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button {
                        enqueueAlbum()
                    } label: {
                        Label("加入佇列", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    if isMultiSelecting && !selectedTrackIDs.isEmpty {
                        Button {
                            openSelectedTracksPlaylistPicker()
                        } label: {
                            Label("已選 \(selectedTrackIDs.count) 首加入播放清單", systemImage: "text.badge.plus")
                        }
                        Divider()
                    }
                    Button {
                        openAlbumPlaylistPicker()
                    } label: {
                        Label("整張加入播放清單", systemImage: "music.note.list")
                    }
                    Button {
                        if isMultiSelecting {
                            exitMultiSelect()
                        } else {
                            enterMultiSelect(preselecting: nil)
                        }
                    } label: {
                        Label(
                            isMultiSelecting ? "結束多選" : "多選歌曲",
                            systemImage: isMultiSelecting ? "checkmark.circle" : "checklist"
                        )
                    }
                    Divider()
                    Button {
                        toggleAlbumFavorite()
                    } label: {
                        Label(
                            hasAnyFavorite ? "取消專輯最愛" : "整張加入最愛",
                            systemImage: hasAnyFavorite ? "heart.slash" : "heart"
                        )
                    }
                    Divider()
                    Button {
                        Task {
                            showToast("正在重新抓取封面…")
                            let ok = await env.refreshAlbumArtwork(for: album, tracks: tracks)
                            showToast(ok ? "已更新專輯封面" : "找不到可用的封面")
                        }
                    } label: {
                        Label("重新抓取封面", systemImage: "photo.badge.arrow.down")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                }
                .disabled(tracks.isEmpty)
                .accessibilityLabel("專輯選項")
            }
        }
        .task(id: env.libraryVersion) {
            await loadTracks()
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
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(spacing: 14) {
            GeometryReader { geo in
                let artSize = min(max(geo.size.width - 96, 180), 268)
                ArtworkImageView(
                    artworkHash: album.effectiveArtworkHash,
                    fallbackTitle: displayTitle,
                    size: .nowPlaying1000,
                    cornerRadius: 22
                )
                .frame(width: artSize, height: artSize)
                .shadow(color: Color.black.opacity(0.18), radius: 18, x: 0, y: 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 274)
            .padding(.top, 4)

            VStack(spacing: 6) {
                Text(displayTitle)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                if let artistID = album.artistID {
                    NavigationLink {
                        ArtistDetailView(
                            artistID: artistID,
                            name: displayArtist,
                            artworkHash: album.artworkHash
                        )
                    } label: {
                        HStack(spacing: 4) {
                            Text(displayArtist)
                                .font(.headline.weight(.medium))
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(OleinPalette.primaryAccent)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(displayArtist)
                        .font(.headline.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Text(metadataSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
        }
    }

    private var metadataSummary: String {
        var parts: [String] = []
        if let year = album.year, year > 0 {
            parts.append(String(year))
        }
        if let genre = album.genre?.trimmingCharacters(in: .whitespacesAndNewlines), !genre.isEmpty {
            parts.append(genre)
        }
        let count = tracks.isEmpty ? album.trackCount : tracks.count
        parts.append("\(count) 首歌曲")
        let totalDur = tracks.isEmpty
            ? album.totalDuration
            : tracks.reduce(0.0) { $0 + max(0, $1.duration) }
        if totalDur > 0 {
            parts.append(LibraryFormatters.totalDuration(totalDur))
        }
        return parts.joined(separator: " • ")
    }

    // MARK: - Controls

    private var controlsSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    playAlbum(shuffled: false)
                } label: {
                    Label("播放", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(OleinPalette.primaryAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)

                Button {
                    playAlbum(shuffled: true)
                } label: {
                    Label("隨機播放", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(OleinPalette.quickActionForeground)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(OleinPalette.quickActionFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)
            }
            .padding(.horizontal, 20)

            HStack(spacing: 28) {
                smallActionButton("text.line.first.and.arrowtriangle.forward", title: "下一首") {
                    playNextAlbum()
                }
                smallActionButton("text.line.last.and.arrowtriangle.forward", title: "加入佇列") {
                    enqueueAlbum()
                }
                smallActionButton("music.note.list", title: "播放清單") {
                    openAlbumPlaylistPicker()
                }
                smallActionButton(
                    hasAnyFavorite ? "heart.fill" : "heart",
                    title: hasAnyFavorite ? "已最愛" : "最愛",
                    tint: hasAnyFavorite ? OleinPalette.favoriteTint : .primary
                ) {
                    toggleAlbumFavorite()
                }
            }
            .opacity(tracks.isEmpty ? 0.45 : 1.0)
            .allowsHitTesting(!tracks.isEmpty)
        }
    }

    private func smallActionButton(
        _ systemImage: String,
        title: String,
        tint: Color = .primary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 56, minHeight: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tracks

    private var trackListSection: some View {
        ForEach(groupedByDisc, id: \.disc) { group in
            if isMultiDisc {
                HStack(spacing: 8) {
                    Image(systemName: "opticaldisc")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OleinPalette.primaryAccent)
                    Text("第 \(group.disc) 片")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 6)
            }

            ForEach(group.items, id: \.track.id) { item in
                let track = item.track
                let isCurrent = env.playerEngine.currentTrack?.id == track.id
                let showAlbumArtistDiff = track.artistName
                    .localizedCaseInsensitiveCompare(album.albumArtist) != .orderedSame

                LibraryTrackRow(
                    track: track,
                    artworkHash: env.effectiveArtworkHash(for: track),
                    trackNumber: track.trackNumber ?? (item.index + 1),
                    showArtwork: false,
                    showAlbumInSubtitle: false,
                    showQualityBadge: true,
                    isCurrentlyPlaying: isCurrent,
                    isMultiSelecting: isMultiSelecting,
                    isSelected: selectedTrackIDs.contains(track.id),
                    onTap: {
                        if isMultiSelecting {
                            toggleSelection(track.id)
                        } else {
                            Task { await env.play(tracks: tracks, startIndex: item.index) }
                        }
                    },
                    onLongPress: {
                        enterMultiSelect(preselecting: track.id)
                    },
                    onToggleFavorite: {
                        Task { await toggleFavorite(track: track, at: item.index) }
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
                    }
                )
                .opacity(showAlbumArtistDiff ? 1.0 : 1.0)

                Divider()
                    .padding(.leading, 54)
                    .opacity(0.45)
            }
        }
    }

    // MARK: - Data & Actions

    private func loadTracks() async {
        isLoading = true
        tracks = await env.tracks(inAlbum: album.id)
        isLoading = false
    }

    private func playAlbum(shuffled: Bool) {
        guard !tracks.isEmpty else { return }
        let startIndex = shuffled ? Int.random(in: 0..<tracks.count) : 0
        Task { await env.play(tracks: tracks, startIndex: startIndex, shuffleMode: shuffled ? .queue : .off) }
    }

    private func playNextAlbum() {
        guard !tracks.isEmpty else { return }
        env.playerEngine.queue.playNext(tracks)
        showToast("已將 \(tracks.count) 首加入下一首")
    }

    private func enqueueAlbum() {
        guard !tracks.isEmpty else { return }
        env.enqueue(tracks)
        showToast("已將 \(tracks.count) 首加入佇列")
    }

    private func openAlbumPlaylistPicker() {
        guard !tracks.isEmpty else { return }
        batchPlaylistTarget = PlaylistBatchTarget(
            title: displayTitle,
            subtitle: displayArtist,
            tracks: tracks,
            suggestedPlaylistName: displayTitle,
            artworkHash: album.effectiveArtworkHash
        )
    }

    // MARK: - Multi-Select

    private enum TrackBatchAction {
        case play, playNext, enqueue
    }

    private func enterMultiSelect(preselecting trackID: UUID?) {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isMultiSelecting = true
            if let trackID {
                selectedTrackIDs.insert(trackID)
            }
        }
        syncSelectionBar()
    }

    private func exitMultiSelect() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isMultiSelecting = false
            selectedTrackIDs.removeAll()
        }
        env.clearTrackSelectionBar(ownerID: selectionBarOwnerID)
    }

    private func toggleSelection(_ id: UUID) {
        if selectedTrackIDs.contains(id) {
            selectedTrackIDs.remove(id)
        } else {
            selectedTrackIDs.insert(id)
        }
        syncSelectionBar()
    }

    private func toggleSelectAll() {
        if selectedTrackIDs.count == tracks.count {
            selectedTrackIDs.removeAll()
        } else {
            selectedTrackIDs = Set(tracks.map(\.id))
        }
        syncSelectionBar()
    }

    private func syncSelectionBar() {
        guard isMultiSelecting else {
            env.clearTrackSelectionBar(ownerID: selectionBarOwnerID)
            return
        }
        env.activeTrackSelectionBar = TrackSelectionBarModel(
            id: selectionBarOwnerID,
            selectedCount: selectedTrackIDs.count,
            totalCount: tracks.count,
            onSelectAllToggle: { toggleSelectAll() },
            onPlay: { performBatchAction(.play) },
            onPlayNext: { performBatchAction(.playNext) },
            onAddToQueue: { performBatchAction(.enqueue) },
            onAddToPlaylist: { openSelectedTracksPlaylistPicker() },
            onToggleFavorite: { performBatchFavorite() },
            onCancel: { exitMultiSelect() }
        )
    }

    private var orderedSelectedTracks: [Track] {
        tracks.filter { selectedTrackIDs.contains($0.id) }
    }

    private func performBatchAction(_ action: TrackBatchAction) {
        let chosen = orderedSelectedTracks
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
        let chosen = orderedSelectedTracks
        guard !chosen.isEmpty else { return }
        let shouldFavorite = chosen.contains { !$0.isFavorite }
        Task {
            for track in chosen {
                if let idx = tracks.firstIndex(where: { $0.id == track.id }),
                   tracks[idx].isFavorite != shouldFavorite {
                    tracks[idx].isFavorite = await env.toggleFavorite(for: tracks[idx])
                }
            }
            showToast(shouldFavorite ? "已將 \(chosen.count) 首加入最愛" : "已取消 \(chosen.count) 首最愛")
        }
        exitMultiSelect()
    }

    private func openSelectedTracksPlaylistPicker() {
        let chosen = orderedSelectedTracks
        guard !chosen.isEmpty else { return }
        batchPlaylistTarget = PlaylistBatchTarget(
            title: "已選 \(chosen.count) 首歌曲",
            subtitle: displayTitle,
            tracks: chosen,
            suggestedPlaylistName: nil,
            artworkHash: album.effectiveArtworkHash
        )
    }

    private func toggleFavorite(track: Track, at index: Int) async {
        let updated = await env.toggleFavorite(for: track)
        if tracks.indices.contains(index) {
            tracks[index].isFavorite = updated
        }
    }

    private func toggleAlbumFavorite() {
        guard !tracks.isEmpty else { return }
        let shouldFavorite = !hasAnyFavorite
        Task {
            for idx in tracks.indices {
                if tracks[idx].isFavorite != shouldFavorite {
                    let result = await env.toggleFavorite(for: tracks[idx])
                    tracks[idx].isFavorite = result
                }
            }
            showToast(shouldFavorite ? "已加入我的最愛" : "已從我的最愛移除")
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

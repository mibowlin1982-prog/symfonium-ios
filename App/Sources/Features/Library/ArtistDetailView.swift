import AudioEngine
import Core
import Indexer
import SwiftUI

/// Artist detail page showing circular avatar, counts, quick playback actions,
/// album grid/carousel, and full track list.
public struct ArtistDetailView: View {
    @Environment(AppEnvironment.self) private var env

    public let artist: ArtistSummary

    @State private var albums: [AlbumSummary] = []
    @State private var tracks: [Track] = []
    @State private var isLoading: Bool = true
    @State private var toastMessage: String?
    @State private var playlistPickerTrack: Track?
    @State private var batchPlaylistTarget: PlaylistBatchTarget?
    @State private var isMultiSelecting: Bool = false
    @State private var selectedTrackIDs: Set<UUID> = []
    @State private var selectionBarOwnerID = UUID()

    public init(artist: ArtistSummary) {
        self.artist = artist
    }

    public init(artistID: UUID, name: String, artworkHash: String? = nil) {
        self.artist = ArtistSummary(
            id: artistID,
            name: name,
            artworkHash: artworkHash
        )
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    headerSection
                    actionButtons
                        .padding(.top, 16)
                        .padding(.bottom, 18)

                    if isLoading && albums.isEmpty && tracks.isEmpty {
                        ProgressView("載入演出者內容中…")
                            .padding(.vertical, 40)
                    } else {
                        if !albums.isEmpty {
                            albumsSection
                                .padding(.bottom, 22)
                        }

                        if !tracks.isEmpty {
                            tracksSection
                        } else if albums.isEmpty {
                            LibraryEmptyStateView(
                                systemImage: "music.mic",
                                title: "尚無內容",
                                message: "找不到此演出者的專輯或歌曲。"
                            )
                        }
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
        .task(id: env.libraryVersion) {
            await loadArtistContent()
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

    private var headerSection: some View {
        VStack(spacing: 12) {
            ArtworkImageView(
                artworkHash: artist.artworkHash ?? albums.first?.effectiveArtworkHash,
                fallbackTitle: artist.name,
                size: .nowPlaying1000,
                cornerRadius: 72
            )
            .frame(width: 144, height: 144)
            .clipShape(Circle())
            .shadow(color: Color.black.opacity(0.16), radius: 14, x: 0, y: 8)
            .padding(.top, 8)

            Text(artist.name.isEmpty ? "未知演出者" : artist.name)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            Text("\(max(albums.count, artist.albumCount)) 張專輯 • \(max(tracks.count, artist.trackCount)) 首歌曲")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var actionButtons: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    playAll(shuffled: false)
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(OleinPalette.primaryAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)

                Button {
                    playAll(shuffled: true)
                } label: {
                    Label("隨機播放", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(OleinPalette.quickActionForeground)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(OleinPalette.quickActionFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)
            }
            .padding(.horizontal, 20)

            HStack(spacing: 32) {
                Button {
                    guard !tracks.isEmpty else { return }
                    env.playerEngine.queue.playNext(tracks)
                    showToast("已將 \(tracks.count) 首加入下一首")
                } label: {
                    Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)

                Button {
                    guard !tracks.isEmpty else { return }
                    env.enqueue(tracks)
                    showToast("已將 \(tracks.count) 首加入佇列")
                } label: {
                    Label("加入佇列", systemImage: "text.line.last.and.arrowtriangle.forward")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)
            }
        }
    }

    private var albumsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "專輯", showChevron: false)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(albums) { album in
                        NavigationLink {
                            AlbumDetailView(album: album)
                        } label: {
                            VStack(alignment: .center, spacing: 6) {
                                ZStack(alignment: .topTrailing) {
                                    ArtworkImageView(
                                        artworkHash: album.effectiveArtworkHash,
                                        fallbackTitle: album.title,
                                        size: .grid300,
                                        cornerRadius: 12
                                    )
                                    .frame(width: 132, height: 132)

                                    if album.hasFavoriteTrack {
                                        Image(systemName: "heart.fill")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(OleinPalette.favoriteTint)
                                            .frame(width: 24, height: 24)
                                            .background(Circle().fill(OleinPalette.playBadgeBackground))
                                            .padding(6)
                                    }
                                }

                                Text(LibraryFormatters.safeAlbumTitle(album.title))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if let year = album.year, year > 0 {
                                    Text(String(year))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 132)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var tracksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "所有歌曲", showChevron: false)
                .padding(.bottom, 4)

            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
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
                            Task { await env.play(tracks: tracks, startIndex: index) }
                        }
                    },
                    onLongPress: {
                        enterMultiSelect(preselecting: track.id)
                    },
                    onToggleFavorite: {
                        Task {
                            let updated = await env.toggleFavorite(for: track)
                            if tracks.indices.contains(index) {
                                tracks[index].isFavorite = updated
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
                    }
                )
            }
        }
    }

    private func loadArtistContent() async {
        isLoading = true
        async let fetchedAlbums = env.albums(forArtist: artist.id)
        async let fetchedTracks = env.tracks(forArtist: artist.id)
        albums = await fetchedAlbums
        tracks = await fetchedTracks
        isLoading = false
    }

    private func playAll(shuffled: Bool) {
        guard !tracks.isEmpty else { return }
        let startIndex = shuffled ? Int.random(in: 0..<tracks.count) : 0
        Task { await env.play(tracks: tracks, startIndex: startIndex, shuffleMode: shuffled ? .queue : .off) }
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
            subtitle: artist.name.isEmpty ? nil : artist.name,
            tracks: chosen,
            suggestedPlaylistName: nil,
            artworkHash: artist.artworkHash ?? albums.first?.effectiveArtworkHash
        )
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

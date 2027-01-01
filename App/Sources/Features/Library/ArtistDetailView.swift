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
            .background(OlienPalette.background.ignoresSafeArea())

            if let toastMessage {
                LibraryToastBanner(message: toastMessage)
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
                queueTracks: tracks,
                artworkURLProvider: PlaylistArtworkLookup.provider(size: .grid300)
            )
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
                        .background(OlienPalette.primaryAccent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(tracks.isEmpty)

                Button {
                    playAll(shuffled: true)
                } label: {
                    Label("隨機播放", systemImage: "shuffle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(OlienPalette.quickActionForeground)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(OlienPalette.quickActionFill, in: Capsule())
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
                                            .foregroundStyle(OlienPalette.favoriteTint)
                                            .frame(width: 24, height: 24)
                                            .background(Circle().fill(OlienPalette.playBadgeBackground))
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
                    onTap: {
                        Task { await env.play(tracks: tracks, startIndex: index) }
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
        let ordered = shuffled ? tracks.shuffled() : tracks
        Task { await env.play(tracks: ordered, startIndex: 0) }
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

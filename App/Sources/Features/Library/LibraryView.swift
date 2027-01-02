import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import SwiftUI

/// Secondary Library hub view exposing quick access to Albums, Artists, Songs, Queue,
/// remote Folder Browser, Genres, Playlists, and Smart Playlists.
/// Note: `ArtistSummary` is defined canonically in `AppEnvironment+Queries.swift`.
public struct LibraryView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var counts: (albums: Int, artists: Int, tracks: Int) = (0, 0, 0)
    @State private var genres: [String] = []
    @State private var playlists: [Playlist] = []
    @State private var isShowingNewPlaylistAlert = false
    @State private var newPlaylistName = ""

    public init() {}

    /// Legacy convenience initializer kept for source compatibility.
    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        artworkCache: ArtworkCache = ArtworkCache()
    ) {}

    public var body: some View {
        NavigationStack {
            List {
                Section("音樂庫") {
                    NavigationLink {
                        AlbumsTabView()
                    } label: {
                        hubRow("所有專輯", systemImage: "record.circle", count: "\(counts.albums)")
                    }

                    NavigationLink {
                        ArtistsTabView()
                    } label: {
                        hubRow("演出者", systemImage: "person.2", count: "\(counts.artists)")
                    }

                    NavigationLink {
                        SongsTabView()
                    } label: {
                        hubRow("歌曲", systemImage: "music.note", count: "\(counts.tracks)")
                    }

                    NavigationLink {
                        QueueTabView()
                    } label: {
                        hubRow("播放佇列", systemImage: "list.bullet", count: "\(env.playerEngine.queue.count)")
                    }

                    NavigationLink {
                        FolderBrowserView()
                    } label: {
                        hubRow("遠端資料夾", systemImage: "folder.fill", count: "\(env.servers.count)")
                    }
                }
                .listRowBackground(OleinPalette.surface)

                if !genres.isEmpty {
                    Section("曲風") {
                        ForEach(genres, id: \.self) { genre in
                            NavigationLink {
                                GenreDetailListView(genre: genre)
                            } label: {
                                Label(genre, systemImage: "guitars")
                            }
                        }
                    }
                    .listRowBackground(OleinPalette.surface)
                }

                Section {
                    if playlists.isEmpty {
                        Text("尚未建立播放清單")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(playlists) { playlist in
                            NavigationLink {
                                LibraryPlaylistDetailView(playlist: playlist)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.name)
                                        .font(.body.weight(.medium))
                                    Text("\(playlist.trackCount) 首歌曲")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("播放清單")
                        Spacer()
                        Button {
                            newPlaylistName = ""
                            isShowingNewPlaylistAlert = true
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(OleinPalette.primaryAccent)
                        }
                        .accessibilityLabel("新增播放清單")
                    }
                }
                .listRowBackground(OleinPalette.surface)

                Section("智慧播放清單") {
                    ForEach(Self.defaultSmartPlaylists) { rule in
                        NavigationLink {
                            LibrarySmartPlaylistDetailView(rule: rule)
                        } label: {
                            Label(rule.name, systemImage: "wand.and.stars")
                        }
                    }
                }
                .listRowBackground(OleinPalette.surface)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(OleinPalette.background.ignoresSafeArea())
            .contentMargins(.bottom, 118, for: .scrollContent)
            .navigationTitle("媒體庫")
            .alert("新增播放清單", isPresented: $isShowingNewPlaylistAlert) {
                TextField("播放清單名稱", text: $newPlaylistName)
                Button("取消", role: .cancel) {}
                Button("建立") {
                    Task { await createPlaylist(name: newPlaylistName) }
                }
            }
            .task(id: env.libraryVersion) {
                await reload()
            }
        }
    }

    private func hubRow(_ title: String, systemImage: String, count: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(OleinPalette.primaryAccent)
                .frame(width: 28)
            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
            Spacer()
            Text(count)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func reload() async {
        async let fetchedCounts = env.libraryCounts()
        async let fetchedGenres = env.allGenres()
        async let fetchedPlaylists = loadPlaylists()
        counts = await fetchedCounts
        genres = await fetchedGenres
        playlists = await fetchedPlaylists
    }

    private func loadPlaylists() async -> [Playlist] {
        (try? await env.database.dbWriter.read { db in
            try Playlist.fetchAll(db, sql: "SELECT * FROM playlists ORDER BY updated_at DESC")
        }) ?? []
    }

    private func createPlaylist(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let playlist = Playlist(name: trimmed)
        try? await env.database.dbWriter.write { db in
            try playlist.insert(db)
        }
        playlists = await loadPlaylists()
    }

    private static var defaultSmartPlaylists: [SmartPlaylistRule] {
        [
            SmartPlaylistRule(
                name: "高解析無損 (24-bit+)",
                matchMode: .all,
                conditions: [
                    SmartPlaylistRule.Condition(field: .bitDepth, op: .greaterThan, value: .int(16))
                ],
                sortBy: .addedAt,
                sortOrder: .descending
            ),
            SmartPlaylistRule(
                name: "離線我的最愛",
                matchMode: .all,
                conditions: [
                    SmartPlaylistRule.Condition(field: .isFavorite, op: .isTrue),
                    SmartPlaylistRule.Condition(field: .isOfflineAvailable, op: .isTrue)
                ],
                sortBy: .playCount,
                sortOrder: .descending
            ),
            SmartPlaylistRule(
                name: "最近加入 (30 天)",
                matchMode: .all,
                conditions: [
                    SmartPlaylistRule.Condition(field: .addedAt, op: .inLastDays, value: .int(30))
                ],
                sortBy: .addedAt,
                sortOrder: .descending
            )
        ]
    }
}

private struct GenreDetailListView: View {
    @Environment(AppEnvironment.self) private var env
    let genre: String
    @State private var tracks: [Track] = []

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    LibraryTrackRow(
                        track: track,
                        artworkHash: env.effectiveArtworkHash(for: track),
                        isCurrentlyPlaying: env.playerEngine.currentTrack?.id == track.id,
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
                        onPlayNext: { env.playNext(track) },
                        onAddToQueue: { env.enqueue([track]) }
                    )
                }
            }
            .padding(.bottom, 118)
        }
        .background(OleinPalette.background.ignoresSafeArea())
        .navigationTitle(genre)
        .task(id: env.libraryVersion) {
            tracks = await env.songs(sort: .artist, ascending: true, genre: genre)
        }
    }
}

private struct LibraryPlaylistDetailView: View {
    @Environment(AppEnvironment.self) private var env
    let playlist: Playlist
    @State private var tracks: [Track] = []

    var body: some View {
        ScrollView {
            if tracks.isEmpty {
                LibraryEmptyStateView(
                    systemImage: "music.note.list",
                    title: "播放清單是空的",
                    message: "此播放清單尚未加入任何歌曲。"
                )
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        LibraryTrackRow(
                            track: track,
                            artworkHash: env.effectiveArtworkHash(for: track),
                            isCurrentlyPlaying: env.playerEngine.currentTrack?.id == track.id,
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
                            onPlayNext: { env.playNext(track) },
                            onAddToQueue: { env.enqueue([track]) }
                        )
                    }
                }
                .padding(.bottom, 118)
            }
        }
        .background(OleinPalette.background.ignoresSafeArea())
        .navigationTitle(playlist.name)
        .task {
            let playlistID = playlist.id.uuidString
            tracks = (try? await env.database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT tracks.* FROM tracks
                        JOIN playlist_tracks ON playlist_tracks.track_id = tracks.id
                        WHERE playlist_tracks.playlist_id = ?
                        ORDER BY playlist_tracks.position ASC
                        """,
                    arguments: [playlistID]
                )
            }) ?? []
        }
    }
}

private struct LibrarySmartPlaylistDetailView: View {
    @Environment(AppEnvironment.self) private var env
    let rule: SmartPlaylistRule
    @State private var tracks: [Track] = []

    var body: some View {
        ScrollView {
            if tracks.isEmpty {
                LibraryEmptyStateView(
                    systemImage: "wand.and.stars",
                    title: "沒有符合條件的歌曲",
                    message: "目前沒有歌曲符合「\(rule.name)」規則。"
                )
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                        LibraryTrackRow(
                            track: track,
                            artworkHash: env.effectiveArtworkHash(for: track),
                            isCurrentlyPlaying: env.playerEngine.currentTrack?.id == track.id,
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
                            onPlayNext: { env.playNext(track) },
                            onAddToQueue: { env.enqueue([track]) }
                        )
                    }
                }
                .padding(.bottom, 118)
            }
        }
        .background(OleinPalette.background.ignoresSafeArea())
        .navigationTitle(rule.name)
        .task(id: env.libraryVersion) {
            tracks = (try? await env.database.fetchTracks(for: rule)) ?? []
        }
    }
}

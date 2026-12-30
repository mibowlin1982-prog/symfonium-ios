import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import Observation
import SwiftUI

/// Sub-tabs available inside `LibraryView`.
public enum LibrarySegment: String, CaseIterable, Identifiable, Sendable {
    case albums = "Albums"
    case artists = "Artists"
    case genres = "Genres"
    case songs = "Songs"
    case playlists = "Playlists"
    case smartPlaylists = "Smart Playlists"

    public var id: String { rawValue }
}

/// Toggle for the Artists segment: Album Artist vs Track Artist.
public enum ArtistBrowseMode: String, CaseIterable, Identifiable, Sendable {
    case albumArtist = "Album Artists"
    case trackArtist = "Track Artists"

    public var id: String { rawValue }
}

public struct GenreSummary: Identifiable, Sendable, Hashable {
    public var id: String { name }
    public let name: String
    public let trackCount: Int
    public let albumCount: Int
}

public struct ArtistSummary: Identifiable, Sendable, Hashable {
    public var id: String { name }
    public let name: String
    public let trackCount: Int
    public let albumCount: Int
    public let artworkHash: String?
}

struct LibrarySnapshot: Sendable {
    let albums: [Album]
    let albumArtists: [ArtistSummary]
    let trackArtists: [ArtistSummary]
    let genres: [GenreSummary]
    let tracks: [Track]
    let playlists: [Playlist]
    let smartPlaylists: [SmartPlaylistRule]
}

/// ViewModel for `LibraryView`. All GRDB queries execute off `@MainActor`.
@MainActor
@Observable
public final class LibraryViewModel {
    public var selectedSegment: LibrarySegment = .albums
    public var artistBrowseMode: ArtistBrowseMode = .albumArtist
    public var filterState: LibraryFilterState = LibraryFilterState()

    public private(set) var albums: [Album] = []
    public private(set) var albumArtists: [ArtistSummary] = []
    public private(set) var trackArtists: [ArtistSummary] = []
    public private(set) var genres: [GenreSummary] = []
    public private(set) var tracks: [Track] = []
    public private(set) var playlists: [Playlist] = []
    public private(set) var smartPlaylists: [SmartPlaylistRule] = []
    public private(set) var isLoading: Bool = false
    public private(set) var errorMessage: String?

    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func loadLibrary() async {
        isLoading = true
        errorMessage = nil
        do {
            let snapshot = try await Self.fetchSnapshot(database: database)
            albums = snapshot.albums
            albumArtists = snapshot.albumArtists
            trackArtists = snapshot.trackArtists
            genres = snapshot.genres
            tracks = snapshot.tracks
            playlists = snapshot.playlists
            smartPlaylists = snapshot.smartPlaylists
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    public var filteredTracks: [Track] {
        let matching = tracks.filter { filterState.matches($0) }
        return sortTracks(matching)
    }

    public var filteredAlbums: [Album] {
        let matching: [Album]
        if filterState.hasActiveFilters {
            let matchingAlbumIDs = Set(filteredTracks.compactMap(\.albumID))
            matching = albums.filter { matchingAlbumIDs.contains($0.id) }
        } else {
            matching = albums
        }
        return sortAlbums(matching)
    }

    public var displayedArtists: [ArtistSummary] {
        let source = artistBrowseMode == .albumArtist ? albumArtists : trackArtists
        return source.sorted { lhs, rhs in
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return filterState.sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
    }

    public func createPlaylist(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let playlist = Playlist(name: trimmed)
        do {
            try await database.dbWriter.write { db in
                try playlist.insert(db)
            }
            await loadLibrary()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Sorting Helpers

    private func sortTracks(_ input: [Track]) -> [Track] {
        input.sorted { lhs, rhs in
            let asc = filterState.sortAscending
            switch filterState.sortOption {
            case .albumArtist:
                let l = lhs.albumArtistName ?? lhs.artistName
                let r = rhs.albumArtistName ?? rhs.artistName
                return compareStrings(l, r, ascending: asc)
            case .year:
                return compareOptionals(lhs.year ?? 0, rhs.year ?? 0, ascending: asc)
            case .recentlyAdded:
                return compareOptionals(lhs.addedAt, rhs.addedAt, ascending: asc)
            case .title:
                return compareStrings(lhs.title, rhs.title, ascending: asc)
            case .mostPlayed:
                return compareOptionals(lhs.playCount, rhs.playCount, ascending: asc)
            }
        }
    }

    private func sortAlbums(_ input: [Album]) -> [Album] {
        input.sorted { lhs, rhs in
            let asc = filterState.sortAscending
            switch filterState.sortOption {
            case .albumArtist:
                return compareStrings(lhs.albumArtist, rhs.albumArtist, ascending: asc)
            case .year:
                return compareOptionals(lhs.year ?? 0, rhs.year ?? 0, ascending: asc)
            case .recentlyAdded:
                return compareOptionals(lhs.addedAt, rhs.addedAt, ascending: asc)
            case .title:
                return compareStrings(lhs.title, rhs.title, ascending: asc)
            case .mostPlayed:
                return compareOptionals(lhs.trackCount, rhs.trackCount, ascending: asc)
            }
        }
    }

    private func compareStrings(_ lhs: String, _ rhs: String, ascending: Bool) -> Bool {
        let cmp = lhs.localizedCaseInsensitiveCompare(rhs)
        return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
    }

    private func compareOptionals<T: Comparable>(_ lhs: T, _ rhs: T, ascending: Bool) -> Bool {
        ascending ? (lhs < rhs) : (lhs > rhs)
    }

    // MARK: - Background Database Queries (nonisolated off @MainActor)

    nonisolated private static func fetchSnapshot(database: AppDatabase) async throws -> LibrarySnapshot {
        try await database.dbWriter.read { db in
            let albums = try Album.fetchAll(db, sql: "SELECT * FROM albums ORDER BY added_at DESC")
            let tracks = try Track.fetchAll(db, sql: "SELECT * FROM tracks ORDER BY title COLLATE NOCASE ASC")
            let playlists = try Playlist.fetchAll(db, sql: "SELECT * FROM playlists ORDER BY updated_at DESC")

            let albumArtistRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT
                        COALESCE(NULLIF(TRIM(album_artist), ''), NULLIF(TRIM(artist), ''), 'Unknown Artist') AS artist_name,
                        COUNT(*) AS track_count,
                        COUNT(DISTINCT album_id) AS album_count,
                        MAX(artwork_hash) AS artwork_hash
                    FROM tracks
                    GROUP BY artist_name
                    ORDER BY artist_name COLLATE NOCASE ASC
                    """
            )
            let albumArtists = albumArtistRows.map { row in
                ArtistSummary(
                    name: row["artist_name"],
                    trackCount: row["track_count"],
                    albumCount: row["album_count"],
                    artworkHash: row["artwork_hash"]
                )
            }

            let trackArtistRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT
                        COALESCE(NULLIF(TRIM(artist), ''), 'Unknown Artist') AS artist_name,
                        COUNT(*) AS track_count,
                        COUNT(DISTINCT album_id) AS album_count,
                        MAX(artwork_hash) AS artwork_hash
                    FROM tracks
                    GROUP BY artist_name
                    ORDER BY artist_name COLLATE NOCASE ASC
                    """
            )
            let trackArtists = trackArtistRows.map { row in
                ArtistSummary(
                    name: row["artist_name"],
                    trackCount: row["track_count"],
                    albumCount: row["album_count"],
                    artworkHash: row["artwork_hash"]
                )
            }

            let genreRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT
                        COALESCE(NULLIF(TRIM(genre), ''), 'Unknown Genre') AS genre_name,
                        COUNT(*) AS track_count,
                        COUNT(DISTINCT album_id) AS album_count
                    FROM tracks
                    GROUP BY genre_name
                    ORDER BY genre_name COLLATE NOCASE ASC
                    """
            )
            let genres = genreRows.map { row in
                GenreSummary(
                    name: row["genre_name"],
                    trackCount: row["track_count"],
                    albumCount: row["album_count"]
                )
            }

            let smartRows = try Row.fetchAll(db, sql: "SELECT rule_json FROM smart_playlists ORDER BY updated_at DESC")
            let decoder = JSONDecoder()
            let smartPlaylists = smartRows.compactMap { row -> SmartPlaylistRule? in
                guard let json: String = row["rule_json"],
                      let data = json.data(using: .utf8) else { return nil }
                return try? decoder.decode(SmartPlaylistRule.self, from: data)
            }

            return LibrarySnapshot(
                albums: albums,
                albumArtists: albumArtists,
                trackArtists: trackArtists,
                genres: genres,
                tracks: tracks,
                playlists: playlists,
                smartPlaylists: smartPlaylists
            )
        }
    }
}

/// Symfonium-style Library browser with sub-tabs, Album/Track Artist toggle,
/// `FilterChipsBar`, and Smart Playlists.
public struct LibraryView: View {
    @State private var viewModel: LibraryViewModel
    @State private var isShowingNewPlaylistAlert = false
    @State private var newPlaylistName = ""

    private let database: AppDatabase
    private let playerEngine: AudioPlayerEngine
    private let artworkCache: ArtworkCache

    @ScaledMetric(relativeTo: .body) private var gridMinWidth: CGFloat = 152
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 52

    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        artworkCache: ArtworkCache = ArtworkCache()
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self.artworkCache = artworkCache
        self._viewModel = State(initialValue: LibraryViewModel(database: database))
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                segmentPicker
                FilterChipsBar(filterState: $viewModel.filterState)
                Divider()
                contentView
            }
            .navigationTitle("Library")
            .toolbar {
                if viewModel.selectedSegment == .playlists {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            newPlaylistName = ""
                            isShowingNewPlaylistAlert = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("Create Playlist")
                    }
                }
            }
            .alert("New Playlist", isPresented: $isShowingNewPlaylistAlert) {
                TextField("Playlist name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    Task { await viewModel.createPlaylist(name: newPlaylistName) }
                }
            }
            .task {
                await viewModel.loadLibrary()
            }
        }
    }

    private var segmentPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibrarySegment.allCases) { segment in
                    Button {
                        viewModel.selectedSegment = segment
                    } label: {
                        Text(segment.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .foregroundStyle(
                                viewModel.selectedSegment == segment
                                    ? Color(.systemBackground)
                                    : .primary
                            )
                            .background(
                                viewModel.selectedSegment == segment
                                    ? Color.primary
                                    : Color(.secondarySystemFill),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var contentView: some View {
        if viewModel.isLoading && viewModel.tracks.isEmpty {
            ProgressView("Loading library...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch viewModel.selectedSegment {
            case .albums:
                albumsGrid
            case .artists:
                artistsList
            case .genres:
                genresList
            case .songs:
                songsList
            case .playlists:
                playlistsList
            case .smartPlaylists:
                smartPlaylistsList
            }
        }
    }

    // MARK: - Albums

    private var albumsGrid: some View {
        Group {
            if viewModel.filteredAlbums.isEmpty {
                ContentUnavailableView("No Albums", systemImage: "square.stack")
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: gridMinWidth), spacing: 14)],
                        spacing: 18
                    ) {
                        ForEach(viewModel.filteredAlbums) { album in
                            NavigationLink {
                                AlbumTracksDetailView(
                                    album: album,
                                    database: database,
                                    playerEngine: playerEngine,
                                    artworkCache: artworkCache
                                )
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    LibraryArtworkView(
                                        artworkHash: album.artworkHash,
                                        title: album.title.isEmpty ? "Unknown Album" : album.title,
                                        subtitle: album.albumArtist.isEmpty ? "Unknown Artist" : album.albumArtist,
                                        artworkCache: artworkCache,
                                        size: gridMinWidth,
                                        cornerRadius: 12
                                    )

                                    Text(album.title.isEmpty ? "Unknown Album" : album.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    HStack(spacing: 4) {
                                        Text(album.albumArtist.isEmpty ? "Unknown Artist" : album.albumArtist)
                                        if let year = album.year {
                                            Text("• \(String(year))")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                    .padding(.bottom, 84)
                }
                .refreshable {
                    await viewModel.loadLibrary()
                }
            }
        }
    }

    // MARK: - Artists (Album Artist vs Track Artist)

    private var artistsList: some View {
        VStack(spacing: 0) {
            Picker("Artist Mode", selection: $viewModel.artistBrowseMode) {
                ForEach(ArtistBrowseMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if viewModel.displayedArtists.isEmpty {
                ContentUnavailableView("No Artists", systemImage: "music.mic")
            } else {
                List(viewModel.displayedArtists) { artist in
                    NavigationLink {
                        ArtistTracksDetailView(
                            artistName: artist.name,
                            mode: viewModel.artistBrowseMode,
                            database: database,
                            playerEngine: playerEngine,
                            artworkCache: artworkCache
                        )
                    } label: {
                        HStack(spacing: 12) {
                            LibraryArtworkView(
                                artworkHash: artist.artworkHash,
                                title: artist.name,
                                subtitle: artist.name,
                                artworkCache: artworkCache,
                                size: rowArtworkSize,
                                cornerRadius: rowArtworkSize / 2
                            )

                            VStack(alignment: .leading, spacing: 2) {
                                Text(artist.name)
                                    .font(.body.weight(.medium))
                                Text("\(artist.albumCount) albums • \(artist.trackCount) tracks")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .contentMargins(.bottom, 84, for: .scrollContent)
            }
        }
    }

    // MARK: - Genres

    private var genresList: some View {
        Group {
            if viewModel.genres.isEmpty {
                ContentUnavailableView("No Genres", systemImage: "guitars")
            } else {
                List(viewModel.genres) { genre in
                    NavigationLink {
                        GenreTracksDetailView(
                            genre: genre.name,
                            database: database,
                            playerEngine: playerEngine,
                            artworkCache: artworkCache
                        )
                    } label: {
                        HStack {
                            Text(genre.name)
                                .font(.body.weight(.medium))
                            Spacer()
                            Text("\(genre.trackCount) tracks")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.plain)
                .contentMargins(.bottom, 84, for: .scrollContent)
            }
        }
    }

    // MARK: - Songs

    private var songsList: some View {
        Group {
            let tracks = viewModel.filteredTracks
            if tracks.isEmpty {
                ContentUnavailableView("No Songs", systemImage: "music.note")
            } else {
                List(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    TrackMetadataRow(
                        track: track,
                        artworkCache: artworkCache,
                        artworkSize: rowArtworkSize
                    ) {
                        Task { await playerEngine.play(tracks: tracks, startIndex: index) }
                    }
                }
                .listStyle(.plain)
                .contentMargins(.bottom, 84, for: .scrollContent)
            }
        }
    }

    // MARK: - Playlists

    private var playlistsList: some View {
        Group {
            if viewModel.playlists.isEmpty {
                ContentUnavailableView(
                    "No Playlists",
                    systemImage: "music.note.list",
                    description: Text("Tap + to create a playlist.")
                )
            } else {
                List(viewModel.playlists) { playlist in
                    NavigationLink {
                        PlaylistDetailView(
                            playlist: playlist,
                            database: database,
                            playerEngine: playerEngine,
                            artworkCache: artworkCache
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(playlist.name)
                                .font(.body.weight(.medium))
                            Text("\(playlist.trackCount) tracks")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.plain)
                .contentMargins(.bottom, 84, for: .scrollContent)
            }
        }
    }

    // MARK: - Smart Playlists

    private var smartPlaylistsList: some View {
        let rules = viewModel.smartPlaylists.isEmpty ? Self.defaultSmartPlaylists : viewModel.smartPlaylists
        return List(rules) { rule in
            NavigationLink {
                SmartPlaylistDetailView(
                    rule: rule,
                    database: database,
                    playerEngine: playerEngine,
                    artworkCache: artworkCache
                )
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Label(rule.name, systemImage: "wand.and.stars")
                        .font(.body.weight(.medium))
                    Text("\(rule.conditions.count) rule(s) • Sort by \(rule.sortBy.rawValue)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 84, for: .scrollContent)
    }

    private static var defaultSmartPlaylists: [SmartPlaylistRule] {
        [
            SmartPlaylistRule(
                name: "Hi-Res Lossless (24-bit+)",
                matchMode: .all,
                conditions: [
                    SmartPlaylistRule.Condition(field: .bitDepth, op: .greaterThan, value: .int(16))
                ],
                sortBy: .addedAt,
                sortOrder: .descending
            ),
            SmartPlaylistRule(
                name: "Offline Favorites",
                matchMode: .all,
                conditions: [
                    SmartPlaylistRule.Condition(field: .isFavorite, op: .isTrue),
                    SmartPlaylistRule.Condition(field: .isOfflineAvailable, op: .isTrue)
                ],
                sortBy: .playCount,
                sortOrder: .descending
            ),
            SmartPlaylistRule(
                name: "Recently Added (30 Days)",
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

/// Shared track row displaying metadata tags (never raw filenames) and audio quality pill.
struct TrackMetadataRow: View {
    let track: Track
    let artworkCache: ArtworkCache
    let artworkSize: CGFloat
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                LibraryArtworkView(
                    artworkHash: track.artworkHash,
                    title: safeTitle,
                    subtitle: safeArtist,
                    artworkCache: artworkCache,
                    size: artworkSize,
                    cornerRadius: 8
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(safeTitle)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(safeSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(track.formattedQualityBadge)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())

                        if track.isOfflineAvailable {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }

                        if track.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.caption2)
                                .foregroundStyle(.pink)
                        }
                    }
                }

                Spacer(minLength: 4)

                Text(formatDuration(track.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var safeTitle: String {
        let t = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Unknown Track" : t
    }

    private var safeArtist: String {
        let a = track.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? "Unknown Artist" : a
    }

    private var safeSubtitle: String {
        let album = (track.albumTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if album.isEmpty {
            return safeArtist
        }
        return "\(safeArtist) • \(album)"
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

// MARK: - Detail Views

private struct AlbumTracksDetailView: View {
    let album: Album
    let database: AppDatabase
    let playerEngine: AudioPlayerEngine
    let artworkCache: ArtworkCache

    @State private var tracks: [Track] = []
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 46

    var body: some View {
        List(Array(tracks.enumerated()), id: \.element.id) { index, track in
            TrackMetadataRow(track: track, artworkCache: artworkCache, artworkSize: rowArtworkSize) {
                Task { await playerEngine.play(tracks: tracks, startIndex: index) }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 84, for: .scrollContent)
        .navigationTitle(album.title.isEmpty ? "Unknown Album" : album.title)
        .task {
            let albumID = album.id.uuidString
            tracks = (try? await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE album_id = ?
                        ORDER BY COALESCE(disc_number, 1), COALESCE(track_number, 0), title
                        """,
                    arguments: [albumID]
                )
            }) ?? []
        }
    }
}

private struct ArtistTracksDetailView: View {
    let artistName: String
    let mode: ArtistBrowseMode
    let database: AppDatabase
    let playerEngine: AudioPlayerEngine
    let artworkCache: ArtworkCache

    @State private var tracks: [Track] = []
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 46

    var body: some View {
        List(Array(tracks.enumerated()), id: \.element.id) { index, track in
            TrackMetadataRow(track: track, artworkCache: artworkCache, artworkSize: rowArtworkSize) {
                Task { await playerEngine.play(tracks: tracks, startIndex: index) }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 84, for: .scrollContent)
        .navigationTitle(artistName)
        .task {
            let col = mode == .albumArtist ? "COALESCE(NULLIF(TRIM(album_artist), ''), artist)" : "artist"
            tracks = (try? await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: "SELECT * FROM tracks WHERE \(col) = ? ORDER BY album, track_number, title",
                    arguments: [artistName]
                )
            }) ?? []
        }
    }
}

private struct GenreTracksDetailView: View {
    let genre: String
    let database: AppDatabase
    let playerEngine: AudioPlayerEngine
    let artworkCache: ArtworkCache

    @State private var tracks: [Track] = []
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 46

    var body: some View {
        List(Array(tracks.enumerated()), id: \.element.id) { index, track in
            TrackMetadataRow(track: track, artworkCache: artworkCache, artworkSize: rowArtworkSize) {
                Task { await playerEngine.play(tracks: tracks, startIndex: index) }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 84, for: .scrollContent)
        .navigationTitle(genre)
        .task {
            tracks = (try? await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: "SELECT * FROM tracks WHERE COALESCE(NULLIF(TRIM(genre), ''), 'Unknown Genre') = ? ORDER BY artist, album, track_number",
                    arguments: [genre]
                )
            }) ?? []
        }
    }
}

private struct PlaylistDetailView: View {
    let playlist: Playlist
    let database: AppDatabase
    let playerEngine: AudioPlayerEngine
    let artworkCache: ArtworkCache

    @State private var tracks: [Track] = []
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 46

    var body: some View {
        List(Array(tracks.enumerated()), id: \.element.id) { index, track in
            TrackMetadataRow(track: track, artworkCache: artworkCache, artworkSize: rowArtworkSize) {
                Task { await playerEngine.play(tracks: tracks, startIndex: index) }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 84, for: .scrollContent)
        .navigationTitle(playlist.name)
        .task {
            let playlistID = playlist.id.uuidString
            tracks = (try? await database.dbWriter.read { db in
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

private struct SmartPlaylistDetailView: View {
    let rule: SmartPlaylistRule
    let database: AppDatabase
    let playerEngine: AudioPlayerEngine
    let artworkCache: ArtworkCache

    @State private var tracks: [Track] = []
    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 46

    var body: some View {
        List(Array(tracks.enumerated()), id: \.element.id) { index, track in
            TrackMetadataRow(track: track, artworkCache: artworkCache, artworkSize: rowArtworkSize) {
                Task { await playerEngine.play(tracks: tracks, startIndex: index) }
            }
        }
        .listStyle(.plain)
        .contentMargins(.bottom, 84, for: .scrollContent)
        .navigationTitle(rule.name)
        .task {
            tracks = (try? await database.fetchTracks(for: rule)) ?? []
        }
    }
}

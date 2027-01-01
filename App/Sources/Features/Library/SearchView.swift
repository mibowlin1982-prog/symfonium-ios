import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import Observation
import SwiftUI

/// ViewModel for `SearchView`, performing debounced FTS5 (`tracks_fts`) queries
/// with CJK substring fallback and album/artist matching off `@MainActor`.
@MainActor
@Observable
public final class SearchViewModel {
    public var query: String = "" {
        didSet { scheduleSearch() }
    }
    public var filterState: LibraryFilterState = LibraryFilterState()

    public private(set) var albums: [AlbumSummary] = []
    public private(set) var artists: [ArtistSummary] = []
    public private(set) var results: [Track] = []
    public private(set) var genres: [String] = []
    public private(set) var isSearching: Bool = false
    public private(set) var errorMessage: String?

    private weak var environment: AppEnvironment?
    private let database: AppDatabase?
    private var searchTask: Task<Void, Never>?

    public init(database: AppDatabase) {
        self.database = database
        self.environment = nil
    }

    public init(environment: AppEnvironment) {
        self.environment = environment
        self.database = environment.database
        // Restore previous search state immediately so reopening Search preserves results.
        self.query = environment.lastSearchQuery
        self.filterState = environment.lastSearchFilterState
        self.albums = environment.lastSearchAlbums
        self.artists = environment.lastSearchArtists
        self.results = environment.lastSearchTracks
    }

    public func attach(environment: AppEnvironment) {
        self.environment = environment
        let hadNoLocalResults = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && results.isEmpty && albums.isEmpty && artists.isEmpty
        if hadNoLocalResults && !environment.lastSearchQuery.isEmpty {
            self.query = environment.lastSearchQuery
            self.filterState = environment.lastSearchFilterState
            self.albums = environment.lastSearchAlbums
            self.artists = environment.lastSearchArtists
            self.results = environment.lastSearchTracks
        }
    }

    private func persistStateToEnvironment() {
        guard let environment else { return }
        environment.lastSearchQuery = query
        environment.lastSearchFilterState = filterState
        environment.lastSearchAlbums = albums
        environment.lastSearchArtists = artists
        environment.lastSearchTracks = results
    }

    public func loadGenres() async {
        if let environment {
            genres = await environment.allGenres()
        }
    }

    public var filteredResults: [Track] {
        let filtered = results.filter { filterState.matches($0) }
        switch filterState.sortOption {
        case .albumArtist:
            return filtered.sorted {
                let l = $0.albumArtistName ?? $0.artistName
                let r = $1.albumArtistName ?? $1.artistName
                let cmp = l.localizedCaseInsensitiveCompare(r)
                return filterState.sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            }
        case .year:
            return filtered.sorted {
                filterState.sortAscending ? (($0.year ?? 0) < ($1.year ?? 0)) : (($0.year ?? 0) > ($1.year ?? 0))
            }
        case .recentlyAdded:
            return filtered.sorted {
                filterState.sortAscending ? ($0.addedAt < $1.addedAt) : ($0.addedAt > $1.addedAt)
            }
        case .title:
            return filtered.sorted {
                let cmp = $0.title.localizedCaseInsensitiveCompare($1.title)
                return filterState.sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            }
        case .mostPlayed:
            return filtered.sorted {
                filterState.sortAscending ? ($0.playCount < $1.playCount) : ($0.playCount > $1.playCount)
            }
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let currentQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentQuery.isEmpty else {
            albums = []
            artists = []
            results = []
            isSearching = false
            errorMessage = nil
            persistStateToEnvironment()
            return
        }

        // Skip redundant re-fetch when reopening Search with already-cached results for this query.
        if let environment,
           environment.lastSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == currentQuery,
           (!albums.isEmpty || !artists.isEmpty || !results.isEmpty) {
            isSearching = false
            errorMessage = nil
            environment.lastSearchFilterState = filterState
            return
        }

        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            await executeSearch(query: currentQuery)
        }
    }

    public func executeSearch(query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            albums = []
            artists = []
            results = []
            isSearching = false
            persistStateToEnvironment()
            return
        }

        do {
            if let environment {
                let combined = await environment.search(query: trimmed, limit: 60)
                guard !Task.isCancelled else { return }
                albums = combined.albums
                artists = combined.artists
                if !combined.tracks.isEmpty {
                    results = combined.tracks
                } else {
                    results = try await Self.performSubstringTrackFallback(
                        database: environment.database,
                        query: trimmed
                    )
                }
                errorMessage = nil
                persistStateToEnvironment()
            } else if let database {
                let found = try await Self.performFTS5Search(database: database, query: trimmed)
                guard !Task.isCancelled else { return }
                results = found
                albums = []
                artists = []
                errorMessage = nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
        isSearching = false
    }

    // MARK: - Background FTS5 + CJK Substring Fallback

    nonisolated private static func performFTS5Search(
        database: AppDatabase,
        query: String
    ) async throws -> [Track] {
        let normalized = query.precomposedStringWithCanonicalMapping
        let ftsMatches = try await database.searchTracks(query: normalized, limit: 100)
        if !ftsMatches.isEmpty {
            return ftsMatches
        }
        return try await performSubstringTrackFallback(database: database, query: normalized)
    }

    nonisolated private static func performSubstringTrackFallback(
        database: AppDatabase,
        query: String
    ) async throws -> [Track] {
        let normalized = query.precomposedStringWithCanonicalMapping
        return try await database.dbWriter.read { db in
            let escaped = normalized
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let pattern = "%\(escaped)%"
            return try Track.fetchAll(
                db,
                sql: """
                    SELECT * FROM tracks
                    WHERE title LIKE ? ESCAPE '\\'
                       OR artist LIKE ? ESCAPE '\\'
                       OR album_artist LIKE ? ESCAPE '\\'
                       OR album LIKE ? ESCAPE '\\'
                       OR genre LIKE ? ESCAPE '\\'
                    ORDER BY play_count DESC, title COLLATE NOCASE ASC
                    LIMIT 100
                    """,
                arguments: [pattern, pattern, pattern, pattern, pattern]
            )
        }
    }
}

/// Instant FTS5 + CJK search view matching albums, artists, and tracks with `FilterChipsBar`.
public struct SearchView: View {
    @Environment(AppEnvironment.self) private var env

    public var onDismiss: (() -> Void)?

    @State private var viewModel: SearchViewModel?
    @State private var queryText: String = ""
    @State private var filterState: LibraryFilterState = LibraryFilterState()
    @State private var toastMessage: String?

    public init(onDismiss: (() -> Void)? = nil) {
        self.onDismiss = onDismiss
    }

    /// Legacy convenience initializer kept for source compatibility.
    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        artworkCache: ArtworkCache = ArtworkCache(),
        onDismiss: (() -> Void)? = nil
    ) {
        self.onDismiss = onDismiss
        self._viewModel = State(initialValue: SearchViewModel(database: database))
    }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    FilterChipsBar(
                        filterState: $filterState,
                        showSortMenu: true,
                        availableGenres: viewModel?.genres ?? []
                    )
                    resultsContent
                }
                .background(OlienPalette.background.ignoresSafeArea())

                if let toastMessage {
                    LibraryToastBanner(message: toastMessage)
                }
            }
            .navigationTitle("搜尋")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onDismiss {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("關閉", action: onDismiss)
                            .foregroundStyle(OlienPalette.primaryAccent)
                    }
                }
            }
            .searchable(
                text: $queryText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "搜尋歌曲、專輯、演出者或曲風…"
            )
            .onSubmit(of: .search) {
                env.recordSearchQuery(queryText)
            }
            .onChange(of: queryText) { _, newValue in
                viewModel?.query = newValue
            }
            .onChange(of: filterState) { _, newValue in
                viewModel?.filterState = newValue
                env.lastSearchFilterState = newValue
            }
            .onDisappear {
                let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty,
                   let vm = viewModel,
                   (!vm.albums.isEmpty || !vm.artists.isEmpty || !vm.results.isEmpty) {
                    env.recordSearchQuery(trimmed)
                }
            }
            .task {
                if viewModel == nil {
                    let vm = SearchViewModel(environment: env)
                    let restoredQuery = env.lastSearchQuery
                    let restoredFilter = env.lastSearchFilterState
                    queryText = restoredQuery
                    filterState = restoredFilter
                    viewModel = vm
                    await vm.loadGenres()
                    let hasCached = !vm.albums.isEmpty || !vm.artists.isEmpty || !vm.results.isEmpty
                    if !restoredQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasCached {
                        await vm.executeSearch(query: restoredQuery)
                    }
                } else {
                    viewModel?.attach(environment: env)
                    await viewModel?.loadGenres()
                }
            }
        }
    }

    @ViewBuilder
    private var resultsContent: some View {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let vm = viewModel {
            if trimmed.isEmpty {
                if env.searchHistory.isEmpty {
                    LibraryEmptyStateView(
                        systemImage: "magnifyingglass",
                        title: "搜尋你的音樂庫",
                        message: "支援 FTS5 全文搜尋與中文關鍵字比對，可快速找到歌曲、專輯、演出者與曲風。"
                    )
                } else {
                    searchHistorySection
                }
            } else if vm.isSearching && vm.results.isEmpty && vm.albums.isEmpty && vm.artists.isEmpty {
                ProgressView("搜尋中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage = vm.errorMessage {
                LibraryEmptyStateView(
                    systemImage: "exclamationmark.triangle",
                    title: "搜尋發生錯誤",
                    message: errorMessage
                )
            } else if vm.albums.isEmpty && vm.artists.isEmpty && vm.filteredResults.isEmpty {
                LibraryEmptyStateView(
                    systemImage: "magnifyingglass",
                    title: "找不到「\(trimmed)」",
                    message: filterState.hasActiveFilters
                        ? "請試著清除篩選條件或更換關鍵字。"
                        : "請確認關鍵字拼寫，或先完成音樂庫掃描。",
                    buttonTitle: filterState.hasActiveFilters ? "清除篩選" : nil,
                    action: filterState.hasActiveFilters ? { filterState.clearFilters() } : nil
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if !vm.albums.isEmpty {
                            matchingAlbumsSection(vm.albums)
                        }

                        if !vm.artists.isEmpty {
                            matchingArtistsSection(vm.artists)
                        }

                        let tracks = vm.filteredResults
                        if !tracks.isEmpty {
                            matchingTracksSection(tracks)
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 118)
                }
            }
        } else {
            ProgressView("準備搜尋中…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var searchHistorySection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("最近搜尋")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("清除") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            env.clearSearchHistory()
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(OlienPalette.primaryAccent)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                LazyVStack(spacing: 0) {
                    ForEach(env.searchHistory, id: \.self) { term in
                        HStack(spacing: 12) {
                            Button {
                                queryText = term
                                env.recordSearchQuery(term)
                                viewModel?.query = term
                                Task {
                                    await viewModel?.executeSearch(query: term)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Text(term)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .frame(minHeight: 46)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    env.removeSearchHistoryItem(term)
                                }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 32, height: 32)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除搜尋紀錄 \(term)")
                        }
                        .padding(.horizontal, 16)

                        Divider()
                            .padding(.leading, 44)
                            .opacity(0.45)
                    }
                }
            }
            .padding(.bottom, 118)
        }
    }

    private func matchingAlbumsSection(_ albums: [AlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "專輯", showChevron: false)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(albums) { album in
                        NavigationLink {
                            AlbumDetailView(album: album)
                        } label: {
                            VStack(alignment: .center, spacing: 6) {
                                ArtworkImageView(
                                    artworkHash: album.effectiveArtworkHash,
                                    fallbackTitle: album.title,
                                    size: .grid300,
                                    cornerRadius: 12
                                )
                                .frame(width: 112, height: 112)

                                Text(LibraryFormatters.safeAlbumTitle(album.title))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(LibraryFormatters.safeAlbumArtist(album.albumArtist))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: 112)
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture().onEnded {
                            env.recordSearchQuery(queryText)
                        })
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func matchingArtistsSection(_ artists: [ArtistSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "演出者", showChevron: false)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(artists) { artist in
                        NavigationLink {
                            ArtistDetailView(artist: artist)
                        } label: {
                            VStack(spacing: 6) {
                                ArtworkImageView(
                                    artworkHash: artist.artworkHash,
                                    fallbackTitle: artist.name,
                                    size: .grid300,
                                    cornerRadius: 42
                                )
                                .frame(width: 84, height: 84)
                                .clipShape(Circle())

                                Text(artist.name.isEmpty ? "未知演出者" : artist.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .frame(width: 88)
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture().onEnded {
                            env.recordSearchQuery(queryText)
                        })
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func matchingTracksSection(_ tracks: [Track]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionHeader(title: "歌曲", showChevron: false)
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
                        env.recordSearchQuery(queryText)
                        Task { await env.play(tracks: tracks, startIndex: index) }
                    },
                    onToggleFavorite: {
                        Task {
                            _ = await env.toggleFavorite(for: track)
                            await viewModel?.executeSearch(query: queryText)
                        }
                    },
                    onPlayNext: {
                        env.playNext(track)
                        showToast("已加入下一首播放")
                    },
                    onAddToQueue: {
                        env.enqueue([track])
                        showToast("已加入佇列")
                    }
                )
            }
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

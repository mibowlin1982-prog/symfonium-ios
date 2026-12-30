import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import Observation
import SwiftUI

/// ViewModel for `SearchView`, performing debounced FTS5 (`tracks_fts`) queries
/// with CJK substring fallback off `@MainActor`.
@MainActor
@Observable
public final class SearchViewModel {
    public var query: String = "" {
        didSet { scheduleSearch() }
    }
    public var filterState: LibraryFilterState = LibraryFilterState()

    public private(set) var results: [Track] = []
    public private(set) var isSearching: Bool = false
    public private(set) var errorMessage: String?

    private let database: AppDatabase
    private var searchTask: Task<Void, Never>?

    public init(database: AppDatabase) {
        self.database = database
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
            results = []
            isSearching = false
            errorMessage = nil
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
            results = []
            isSearching = false
            return
        }

        do {
            let found = try await Self.performFTS5Search(database: database, query: trimmed)
            guard !Task.isCancelled else { return }
            results = found
            errorMessage = nil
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
        // Normalize NFC/NFD for CJK consistency before querying FTS5.
        let normalized = query.precomposedStringWithCanonicalMapping
        let ftsMatches = try await database.searchTracks(query: normalized, limit: 100)
        if !ftsMatches.isEmpty {
            return ftsMatches
        }

        // CJK / partial substring fallback when FTS5 token prefixes don't match mid-token.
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

/// Instant FTS5 search view with CJK support and `FilterChipsBar`.
public struct SearchView: View {
    @State private var viewModel: SearchViewModel

    private let playerEngine: AudioPlayerEngine
    private let artworkCache: ArtworkCache

    @ScaledMetric(relativeTo: .body) private var rowArtworkSize: CGFloat = 50

    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        artworkCache: ArtworkCache = ArtworkCache()
    ) {
        self.playerEngine = playerEngine
        self.artworkCache = artworkCache
        self._viewModel = State(initialValue: SearchViewModel(database: database))
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                FilterChipsBar(filterState: $viewModel.filterState)
                Divider()
                resultsContent
            }
            .navigationTitle("Search")
            .searchable(
                text: $viewModel.query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Songs, albums, artists, genres..."
            )
        }
    }

    @ViewBuilder
    private var resultsContent: some View {
        let trimmed = viewModel.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            ContentUnavailableView(
                "Search Your Library",
                systemImage: "magnifyingglass",
                description: Text("Instant FTS5 search across tracks, albums, artists, and genres — including CJK titles.")
            )
        } else if viewModel.isSearching && viewModel.results.isEmpty {
            ProgressView("Searching...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage = viewModel.errorMessage {
            ContentUnavailableView(
                "Search Error",
                systemImage: "exclamationmark.triangle",
                description: Text(errorMessage)
            )
        } else if viewModel.filteredResults.isEmpty {
            ContentUnavailableView.search(text: viewModel.query)
        } else {
            let tracks = viewModel.filteredResults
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

import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import Observation
import SwiftUI

/// Customizable sections displayed on the Home Dashboard.
public enum HomeSectionKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case recentlyPlayed = "recently_played"
    case recentlyAdded = "recently_added"
    case mostPlayed = "most_played"
    case randomMix = "random_mix"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .recentlyPlayed: return "Recently Played"
        case .recentlyAdded: return "Recently Added"
        case .mostPlayed: return "Most Played"
        case .randomMix: return "Random Mix"
        }
    }

    public var systemImage: String {
        switch self {
        case .recentlyPlayed: return "clock.arrow.circlepath"
        case .recentlyAdded: return "sparkles"
        case .mostPlayed: return "flame.fill"
        case .randomMix: return "shuffle"
        }
    }
}

public struct HomeSectionPreference: Identifiable, Codable, Sendable, Equatable {
    public let kind: HomeSectionKind
    public var isEnabled: Bool

    public var id: HomeSectionKind { kind }

    public init(kind: HomeSectionKind, isEnabled: Bool = true) {
        self.kind = kind
        self.isEnabled = isEnabled
    }
}

struct HomeDashboardSnapshot: Sendable {
    let recentlyPlayed: [Track]
    let recentlyAddedAlbums: [Album]
    let mostPlayed: [Track]
    let randomMix: [Track]
}

/// ViewModel for `HomeDashboardView`. Executes all GRDB queries asynchronously off `@MainActor`.
@MainActor
@Observable
public final class HomeDashboardViewModel {
    private static let preferencesKey = "symfonium.home.sectionPreferences.v1"

    public private(set) var recentlyPlayed: [Track] = []
    public private(set) var recentlyAddedAlbums: [Album] = []
    public private(set) var mostPlayed: [Track] = []
    public private(set) var randomMix: [Track] = []
    public private(set) var isLoading: Bool = false
    public private(set) var errorMessage: String?

    public var sectionPreferences: [HomeSectionPreference] {
        didSet { savePreferences() }
    }

    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
        self.sectionPreferences = Self.loadPreferences()
    }

    public var enabledSections: [HomeSectionKind] {
        sectionPreferences.filter(\.isEnabled).map(\.kind)
    }

    public func loadDashboard() async {
        isLoading = true
        errorMessage = nil
        do {
            let snapshot = try await Self.fetchSnapshot(database: database)
            recentlyPlayed = snapshot.recentlyPlayed
            recentlyAddedAlbums = snapshot.recentlyAddedAlbums
            mostPlayed = snapshot.mostPlayed
            randomMix = snapshot.randomMix
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    public func reshuffleRandomMix() async {
        do {
            randomMix = try await Self.fetchRandomMix(database: database)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func moveSections(from source: IndexSet, to destination: Int) {
        var updated = sectionPreferences
        updated.move(fromOffsets: source, toOffset: destination)
        sectionPreferences = updated
    }

    public func resetPreferences() {
        sectionPreferences = HomeSectionKind.allCases.map { HomeSectionPreference(kind: $0, isEnabled: true) }
    }

    // MARK: - Background Database Queries (nonisolated off @MainActor)

    nonisolated private static func fetchSnapshot(database: AppDatabase) async throws -> HomeDashboardSnapshot {
        try await database.dbWriter.read { db in
            let recentlyPlayed = try Track.fetchAll(
                db,
                sql: """
                    SELECT * FROM tracks
                    WHERE last_played_at IS NOT NULL
                    ORDER BY last_played_at DESC
                    LIMIT 20
                    """
            )

            let recentlyAddedAlbums = try Album.fetchAll(
                db,
                sql: """
                    SELECT * FROM albums
                    ORDER BY added_at DESC
                    LIMIT 20
                    """
            )

            let mostPlayed = try Track.fetchAll(
                db,
                sql: """
                    SELECT * FROM tracks
                    WHERE play_count > 0
                    ORDER BY play_count DESC, last_played_at DESC
                    LIMIT 20
                    """
            )

            let randomMix = try Track.fetchAll(
                db,
                sql: """
                    SELECT * FROM tracks
                    ORDER BY RANDOM()
                    LIMIT 20
                    """
            )

            return HomeDashboardSnapshot(
                recentlyPlayed: recentlyPlayed,
                recentlyAddedAlbums: recentlyAddedAlbums,
                mostPlayed: mostPlayed,
                randomMix: randomMix
            )
        }
    }

    nonisolated private static func fetchRandomMix(database: AppDatabase) async throws -> [Track] {
        try await database.dbWriter.read { db in
            try Track.fetchAll(
                db,
                sql: """
                    SELECT * FROM tracks
                    ORDER BY RANDOM()
                    LIMIT 20
                    """
            )
        }
    }

    private static func loadPreferences() -> [HomeSectionPreference] {
        if let data = UserDefaults.standard.data(forKey: preferencesKey),
           let decoded = try? JSONDecoder().decode([HomeSectionPreference].self, from: data),
           !decoded.isEmpty {
            let existingKinds = Set(decoded.map(\.kind))
            let missing = HomeSectionKind.allCases
                .filter { !existingKinds.contains($0) }
                .map { HomeSectionPreference(kind: $0, isEnabled: true) }
            return decoded + missing
        }
        return HomeSectionKind.allCases.map { HomeSectionPreference(kind: $0, isEnabled: true) }
    }

    private func savePreferences() {
        if let data = try? JSONEncoder().encode(sectionPreferences) {
            UserDefaults.standard.set(data, forKey: Self.preferencesKey)
        }
    }
}

/// Symfonium-inspired customizable Home Dashboard.
public struct HomeDashboardView: View {
    @State private var viewModel: HomeDashboardViewModel
    @State private var isShowingCustomizeSheet = false

    private let database: AppDatabase
    private let playerEngine: AudioPlayerEngine
    private let artworkCache: ArtworkCache

    @ScaledMetric(relativeTo: .body) private var cardArtworkSize: CGFloat = 148

    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        artworkCache: ArtworkCache = ArtworkCache()
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self.artworkCache = artworkCache
        self._viewModel = State(initialValue: HomeDashboardViewModel(database: database))
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    if let errorMessage = viewModel.errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 16)
                    }

                    if viewModel.isLoading && isAllEmpty {
                        ProgressView("Loading library...")
                            .frame(maxWidth: .infinity, minHeight: 220)
                    } else if isAllEmpty {
                        emptyStateView
                    } else {
                        ForEach(viewModel.enabledSections) { section in
                            sectionView(for: section)
                        }
                    }
                }
                .padding(.vertical, 16)
                .padding(.bottom, 84)
            }
            .navigationTitle("Home")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            Task { await viewModel.reshuffleRandomMix() }
                        } label: {
                            Image(systemName: "shuffle")
                        }
                        .accessibilityLabel("Reshuffle Random Mix")

                        Button {
                            isShowingCustomizeSheet = true
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .accessibilityLabel("Customize Home sections")
                    }
                }
            }
            .refreshable {
                await viewModel.loadDashboard()
            }
            .task {
                await viewModel.loadDashboard()
            }
            .sheet(isPresented: $isShowingCustomizeSheet) {
                HomeCustomizeSheet(viewModel: viewModel)
            }
        }
    }

    private var isAllEmpty: Bool {
        viewModel.recentlyPlayed.isEmpty &&
        viewModel.recentlyAddedAlbums.isEmpty &&
        viewModel.mostPlayed.isEmpty &&
        viewModel.randomMix.isEmpty
    }

    private var emptyStateView: some View {
        ContentUnavailableView(
            "Your Library Is Empty",
            systemImage: "music.note.house",
            description: Text("Add a Synology NAS or remote media server in Settings, or browse folders directly.")
        )
        .padding(.top, 48)
    }

    @ViewBuilder
    private func sectionView(for section: HomeSectionKind) -> some View {
        switch section {
        case .recentlyPlayed:
            if !viewModel.recentlyPlayed.isEmpty {
                trackCarouselSection(
                    title: section.title,
                    systemImage: section.systemImage,
                    tracks: viewModel.recentlyPlayed
                )
            }
        case .recentlyAdded:
            if !viewModel.recentlyAddedAlbums.isEmpty {
                albumCarouselSection(
                    title: section.title,
                    systemImage: section.systemImage,
                    albums: viewModel.recentlyAddedAlbums
                )
            }
        case .mostPlayed:
            if !viewModel.mostPlayed.isEmpty {
                trackCarouselSection(
                    title: section.title,
                    systemImage: section.systemImage,
                    tracks: viewModel.mostPlayed
                )
            }
        case .randomMix:
            if !viewModel.randomMix.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(section.title, systemImage: section.systemImage)
                            .font(.title3.weight(.bold))
                        Spacer()
                        Button("Play All") {
                            Task { await playerEngine.play(tracks: viewModel.randomMix, startIndex: 0) }
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16)

                    trackCarousel(tracks: viewModel.randomMix)
                }
            }
        }
    }

    private func trackCarouselSection(title: String, systemImage: String, tracks: [Track]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.title3.weight(.bold))
                .padding(.horizontal, 16)

            trackCarousel(tracks: tracks)
        }
    }

    private func trackCarousel(tracks: [Track]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    Button {
                        Task { await playerEngine.play(tracks: tracks, startIndex: index) }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            LibraryArtworkView(
                                artworkHash: track.artworkHash,
                                title: displayTitle(for: track),
                                subtitle: displayArtist(for: track),
                                artworkCache: artworkCache,
                                size: cardArtworkSize,
                                cornerRadius: 12
                            )

                            Text(displayTitle(for: track))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text(displayArtist(for: track))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Text(track.formattedQualityBadge)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(width: cardArtworkSize, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func albumCarouselSection(title: String, systemImage: String, albums: [Album]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.title3.weight(.bold))
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(albums) { album in
                        Button {
                            Task { await playAlbum(album) }
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                LibraryArtworkView(
                                    artworkHash: album.artworkHash,
                                    title: album.title.isEmpty ? "Unknown Album" : album.title,
                                    subtitle: album.albumArtist.isEmpty ? "Unknown Artist" : album.albumArtist,
                                    artworkCache: artworkCache,
                                    size: cardArtworkSize,
                                    cornerRadius: 12
                                )

                                Text(album.title.isEmpty ? "Unknown Album" : album.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(album.albumArtist.isEmpty ? "Unknown Artist" : album.albumArtist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(width: cardArtworkSize, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func playAlbum(_ album: Album) async {
        let albumID = album.id.uuidString
        let tracks = (try? await database.dbWriter.read { db in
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
        if !tracks.isEmpty {
            await playerEngine.play(tracks: tracks, startIndex: 0)
        }
    }

    private func displayTitle(for track: Track) -> String {
        let trimmed = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown Track" : trimmed
    }

    private func displayArtist(for track: Track) -> String {
        let trimmed = track.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown Artist" : trimmed
    }
}

private struct HomeCustomizeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: HomeDashboardViewModel

    var body: some View {
        NavigationStack {
            List {
                Section("Visible Sections & Order") {
                    ForEach($viewModel.sectionPreferences) { $pref in
                        Toggle(isOn: $pref.isEnabled) {
                            Label(pref.kind.title, systemImage: pref.kind.systemImage)
                        }
                    }
                    .onMove(perform: viewModel.moveSections)
                }

                Section {
                    Button("Reset to Default", role: .destructive) {
                        viewModel.resetPreferences()
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Customize Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

/// Shared asynchronous artwork loader with monogram fallback (never decodes images on `@MainActor`).
struct LibraryArtworkView: View {
    let artworkHash: String?
    let title: String
    let subtitle: String
    let artworkCache: ArtworkCache
    let size: CGFloat
    let cornerRadius: CGFloat

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                let monogram = ArtworkCache.monogram(for: title, artist: subtitle)
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(hexString: monogram.backgroundColorHex) ?? Color(.tertiarySystemFill))
                    .overlay {
                        Text(monogram.initials)
                            .font(.system(size: max(14, size * 0.28), weight: .bold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.92))
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: artworkHash) {
            await loadArtwork()
        }
    }

    private func loadArtwork() async {
        guard let artworkHash, !artworkHash.isEmpty else {
            image = nil
            return
        }
        guard let url = await artworkCache.cachedArtworkURL(albumHash: artworkHash, size: .grid300) else {
            image = nil
            return
        }
        let decoded = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return UIImage(data: data)
        }.value
        image = decoded
    }
}

private extension Color {
    init?(hexString: String) {
        let cleaned = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let intVal = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((intVal >> 16) & 0xFF) / 255.0
        let g = Double((intVal >> 8) & 0xFF) / 255.0
        let b = Double(intVal & 0xFF) / 255.0
        self.init(red: r, green: g, blue: b)
    }
}

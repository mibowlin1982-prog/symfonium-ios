import Core
import Indexer
import SwiftUI

/// Sort options for the Artists tab.
public enum ArtistSortOption: String, CaseIterable, Identifiable, Sendable {
    case name
    case albumCount
    case trackCount

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .name: return "名稱"
        case .albumCount: return "專輯數量"
        case .trackCount: return "歌曲數量"
        }
    }
}

/// Primary `演出者` tab view supporting circular avatar grid or list modes, sorting, and filtering.
public struct ArtistsTabView: View {
    @Environment(AppEnvironment.self) private var env

    public var onOpenSettings: (() -> Void)?
    public var onOpenSearch: (() -> Void)?
    public var onOpenCast: (() -> Void)?
    public var externalArtist: Binding<ArtistSummary?>?

    @State private var path = NavigationPath()
    @State private var artists: [ArtistSummary] = []
    @State private var sortOption: ArtistSortOption = .name
    @State private var sortAscending: Bool = true
    @State private var albumArtistsOnly: Bool = false
    @State private var isGridView: Bool = true
    @State private var showFilterBar: Bool = false
    @State private var filterText: String = ""
    @State private var isLoading: Bool = true
    @State private var isPresentingSearch: Bool = false

    public init(
        onOpenSettings: (() -> Void)? = nil,
        onOpenSearch: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil,
        externalArtist: Binding<ArtistSummary?>? = nil
    ) {
        self.onOpenSettings = onOpenSettings
        self.onOpenSearch = onOpenSearch
        self.onOpenCast = onOpenCast
        self.externalArtist = externalArtist
    }

    private var displayedArtists: [ArtistSummary] {
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = trimmed.isEmpty
            ? artists
            : artists.filter { $0.name.localizedCaseInsensitiveContains(trimmed) }

        return filtered.sorted { lhs, rhs in
            switch sortOption {
            case .name:
                let lKey = (lhs.sortName?.isEmpty == false ? lhs.sortName! : lhs.name)
                let rKey = (rhs.sortName?.isEmpty == false ? rhs.sortName! : rhs.name)
                let cmp = lKey.localizedCaseInsensitiveCompare(rKey)
                return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            case .albumCount:
                if lhs.albumCount == rhs.albumCount {
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                return sortAscending ? (lhs.albumCount < rhs.albumCount) : (lhs.albumCount > rhs.albumCount)
            case .trackCount:
                if lhs.trackCount == rhs.trackCount {
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                return sortAscending ? (lhs.trackCount < rhs.trackCount) : (lhs.trackCount > rhs.trackCount)
            }
        }
    }

    private var hasActiveFilter: Bool {
        albumArtistsOnly || !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private let threeColumns: [GridItem] = [
        GridItem(.flexible(minimum: 84), spacing: 14),
        GridItem(.flexible(minimum: 84), spacing: 14),
        GridItem(.flexible(minimum: 84), spacing: 14)
    ]

    public var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                TopActionBar(
                    title: "演出者",
                    systemImage: "person.2",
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

                sortAndToolsRow

                LibraryScanningBanner()

                if showFilterBar || hasActiveFilter {
                    filterControlsBar
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                contentSection
            }
            .background(OlienPalette.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: ArtistSummary.self) { artist in
                ArtistDetailView(artist: artist)
            }
            .sheet(isPresented: $isPresentingSearch) {
                SearchView(onDismiss: { isPresentingSearch = false })
            }
            .task(id: "\(env.libraryVersion)|\(albumArtistsOnly)") {
                await loadArtists()
                consumeExternalArtist()
            }
            .onChange(of: externalArtist?.wrappedValue) { _, _ in
                consumeExternalArtist()
            }
        }
    }

    private func consumeExternalArtist() {
        guard let artist = externalArtist?.wrappedValue else { return }
        externalArtist?.wrappedValue = nil
        var nextPath = NavigationPath()
        nextPath.append(artist)
        path = nextPath
    }

    private var sortAndToolsRow: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(ArtistSortOption.allCases) { option in
                    Button {
                        if sortOption == option {
                            sortAscending.toggle()
                        } else {
                            sortOption = option
                            sortAscending = (option == .name)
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

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showFilterBar.toggle()
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(hasActiveFilter ? OlienPalette.primaryAccent : .secondary)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("篩選演出者")

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isGridView.toggle()
                }
            } label: {
                Image(systemName: isGridView ? "square.grid.2x2" : "list.bullet")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isGridView ? "切換為列表檢視" : "切換為格狀檢視")

            Button {
                handleSearchTap()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜尋演出者")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private var filterControlsBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                FilterChipButton(
                    title: "僅專輯演出者",
                    systemImage: "person.crop.circle",
                    isSelected: albumArtistsOnly
                ) {
                    albumArtistsOnly.toggle()
                }

                Spacer()

                if hasActiveFilter {
                    Button {
                        albumArtistsOnly = false
                        filterText = ""
                    } label: {
                        Label("清除", systemImage: "xmark.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("篩選演出者名稱…", text: $filterText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(OlienPalette.surface, in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var contentSection: some View {
        if isLoading && artists.isEmpty {
            ProgressView("載入演出者中…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if displayedArtists.isEmpty {
            ScrollView {
                LibraryEmptyStateView(
                    systemImage: "person.2",
                    title: hasActiveFilter ? "沒有符合條件的演出者" : "尚無演出者",
                    message: hasActiveFilter
                        ? "請清除篩選條件後再試。"
                        : "新增媒體源並掃描音樂庫後即可瀏覽演出者。",
                    buttonTitle: hasActiveFilter ? "清除篩選" : (onOpenSettings != nil ? "前往設定" : nil),
                    action: hasActiveFilter ? {
                        albumArtistsOnly = false
                        filterText = ""
                    } : onOpenSettings
                )
            }
            .refreshable {
                await env.refreshLibraryAndArtwork()
                await loadArtists()
            }
        } else if isGridView {
            ScrollView {
                LazyVGrid(columns: threeColumns, spacing: 20) {
                    ForEach(displayedArtists) { artist in
                        NavigationLink(value: artist) {
                            VStack(spacing: 8) {
                                ArtworkImageView(
                                    artworkHash: artist.artworkHash,
                                    fallbackTitle: artist.name,
                                    size: .grid300,
                                    cornerRadius: 80
                                )
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(Circle())
                                .shadow(color: Color.black.opacity(0.08), radius: 4, x: 0, y: 2)

                                Text(artist.name.isEmpty ? "未知演出者" : artist.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text("\(artist.albumCount) 專輯 • \(artist.trackCount) 首")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 118)
            }
            .refreshable {
                await env.refreshLibraryAndArtwork()
                await loadArtists()
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(displayedArtists) { artist in
                        NavigationLink(value: artist) {
                            HStack(spacing: 14) {
                                ArtworkImageView(
                                    artworkHash: artist.artworkHash,
                                    fallbackTitle: artist.name,
                                    size: .grid300,
                                    cornerRadius: 27
                                )
                                .frame(width: 54, height: 54)
                                .clipShape(Circle())

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(artist.name.isEmpty ? "未知演出者" : artist.name)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)

                                    Text("\(artist.albumCount) 張專輯 • \(artist.trackCount) 首歌曲")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer()

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Divider()
                            .padding(.leading, 84)
                            .opacity(0.45)
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 118)
            }
            .refreshable {
                await env.refreshLibraryAndArtwork()
                await loadArtists()
            }
        }
    }

    private func handleSearchTap() {
        if let onOpenSearch {
            onOpenSearch()
        } else {
            isPresentingSearch = true
        }
    }

    private func loadArtists() async {
        isLoading = true
        artists = await env.artists(albumArtistsOnly: albumArtistsOnly)
        isLoading = false
    }
}

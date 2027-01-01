import Core
import SwiftUI

/// Sort options shared across legacy Library and Search views.
public enum LibrarySortOption: String, CaseIterable, Identifiable, Sendable, Hashable {
    case albumArtist = "演出者"
    case year = "年份"
    case recentlyAdded = "加入日期"
    case title = "名稱"
    case mostPlayed = "播放次數"

    public var id: String { rawValue }
}

/// Filter and sort state for `FilterChipsBar`.
public struct LibraryFilterState: Sendable, Equatable {
    public var offlineOnly: Bool
    public var losslessOnly: Bool
    public var favoritesOnly: Bool
    public var selectedGenre: String?
    public var sortOption: LibrarySortOption
    public var sortAscending: Bool

    public init(
        offlineOnly: Bool = false,
        losslessOnly: Bool = false,
        favoritesOnly: Bool = false,
        selectedGenre: String? = nil,
        sortOption: LibrarySortOption = .recentlyAdded,
        sortAscending: Bool = false
    ) {
        self.offlineOnly = offlineOnly
        self.losslessOnly = losslessOnly
        self.favoritesOnly = favoritesOnly
        self.selectedGenre = selectedGenre
        self.sortOption = sortOption
        self.sortAscending = sortAscending
    }

    public var hasActiveFilters: Bool {
        offlineOnly || losslessOnly || favoritesOnly || (selectedGenre?.isEmpty == false)
    }

    public mutating func clearFilters() {
        offlineOnly = false
        losslessOnly = false
        favoritesOnly = false
        selectedGenre = nil
    }

    /// Returns `true` if `track` satisfies the active filter chips.
    public func matches(_ track: Track) -> Bool {
        if offlineOnly && !track.isOfflineAvailable {
            return false
        }
        if losslessOnly && !Self.isLosslessFormat(track.audioFormat, bitDepth: track.bitDepth) {
            return false
        }
        if favoritesOnly && !track.isFavorite {
            return false
        }
        if let genre = selectedGenre, !genre.isEmpty {
            let trackGenre = (track.genre ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if trackGenre.caseInsensitiveCompare(genre) != .orderedSame {
                return false
            }
        }
        return true
    }

    public static func isLosslessFormat(_ format: String, bitDepth: Int?) -> Bool {
        let upper = format.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if ["FLAC", "ALAC", "WAV", "AIFF", "AIF", "DSD", "DSF", "DFF", "PCM"].contains(upper) {
            return true
        }
        if let bitDepth, bitDepth >= 16, upper == "M4A" {
            return true
        }
        return false
    }
}

/// Horizontal sort and filter chip bar supporting Dynamic Type, zh-Hant labels, and Olien styling.
public struct FilterChipsBar: View {
    @Binding private var filterState: LibraryFilterState
    private let showSortMenu: Bool
    private let availableGenres: [String]

    public init(
        filterState: Binding<LibraryFilterState>,
        showSortMenu: Bool = true,
        availableGenres: [String] = []
    ) {
        self._filterState = filterState
        self.showSortMenu = showSortMenu
        self.availableGenres = availableGenres
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FilterChipButton(
                    title: "我的最愛",
                    systemImage: filterState.favoritesOnly ? "heart.fill" : "heart",
                    isSelected: filterState.favoritesOnly
                ) {
                    filterState.favoritesOnly.toggle()
                }

                FilterChipButton(
                    title: "無損音質",
                    systemImage: "waveform",
                    isSelected: filterState.losslessOnly
                ) {
                    filterState.losslessOnly.toggle()
                }

                FilterChipButton(
                    title: "離線可用",
                    systemImage: filterState.offlineOnly ? "arrow.down.circle.fill" : "arrow.down.circle",
                    isSelected: filterState.offlineOnly
                ) {
                    filterState.offlineOnly.toggle()
                }

                if !availableGenres.isEmpty {
                    genreMenuChip
                }

                if showSortMenu {
                    sortMenuChip
                }

                if filterState.hasActiveFilters {
                    Button {
                        filterState.clearFilters()
                    } label: {
                        Label("清除", systemImage: "xmark.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .foregroundStyle(.secondary)
                            .background(OlienPalette.surface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除所有篩選條件")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private var genreMenuChip: some View {
        Menu {
            Button {
                filterState.selectedGenre = nil
            } label: {
                HStack {
                    Text("所有曲風")
                    if filterState.selectedGenre == nil {
                        Image(systemName: "checkmark")
                    }
                }
            }
            Divider()
            ForEach(availableGenres, id: \.self) { genre in
                Button {
                    filterState.selectedGenre = genre
                } label: {
                    HStack {
                        Text(genre)
                        if filterState.selectedGenre == genre {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            let isActive = filterState.selectedGenre != nil
            HStack(spacing: 5) {
                Image(systemName: "guitars")
                Text(filterState.selectedGenre ?? "曲風")
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundStyle(isActive ? OlienPalette.quickActionForeground : .primary)
            .background(
                isActive ? OlienPalette.quickActionFill : OlienPalette.surface,
                in: Capsule()
            )
        }
        .accessibilityLabel("依曲風篩選")
    }

    private var sortMenuChip: some View {
        Menu {
            ForEach(LibrarySortOption.allCases) { option in
                Button {
                    if filterState.sortOption == option {
                        filterState.sortAscending.toggle()
                    } else {
                        filterState.sortOption = option
                        filterState.sortAscending = (option == .albumArtist || option == .title)
                    }
                } label: {
                    HStack {
                        Text(option.rawValue)
                        if filterState.sortOption == option {
                            Image(systemName: filterState.sortAscending ? "arrow.up" : "arrow.down")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                Text(filterState.sortOption.rawValue)
                    .lineLimit(1)
                Image(systemName: filterState.sortAscending ? "arrow.up" : "arrow.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundStyle(.primary)
            .background(OlienPalette.surface, in: Capsule())
        }
        .accessibilityLabel("排序方式：\(filterState.sortOption.rawValue)")
    }
}

/// Capsule chip button styled for Olein Player.
struct FilterChipButton: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                Text(title)
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundStyle(isSelected ? OlienPalette.quickActionForeground : .primary)
            .background(
                isSelected ? OlienPalette.quickActionFill : OlienPalette.surface,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSelected ? OlienPalette.primaryAccent.opacity(0.35) : Color.primary.opacity(0.08),
                        lineWidth: 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

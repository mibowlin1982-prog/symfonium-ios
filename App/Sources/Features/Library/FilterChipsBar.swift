import Core
import SwiftUI

/// Sort options shared across Library and Search views.
public enum LibrarySortOption: String, CaseIterable, Identifiable, Sendable, Hashable {
    case albumArtist = "Album Artist"
    case year = "Year"
    case recentlyAdded = "Recently Added"
    case title = "Title"
    case mostPlayed = "Most Played"

    public var id: String { rawValue }
}

/// Filter and sort state for `FilterChipsBar`.
public struct LibraryFilterState: Sendable, Equatable {
    public var offlineOnly: Bool
    public var losslessOnly: Bool
    public var favoritesOnly: Bool
    public var sortOption: LibrarySortOption
    public var sortAscending: Bool

    public init(
        offlineOnly: Bool = false,
        losslessOnly: Bool = false,
        favoritesOnly: Bool = false,
        sortOption: LibrarySortOption = .recentlyAdded,
        sortAscending: Bool = false
    ) {
        self.offlineOnly = offlineOnly
        self.losslessOnly = losslessOnly
        self.favoritesOnly = favoritesOnly
        self.sortOption = sortOption
        self.sortAscending = sortAscending
    }

    public var hasActiveFilters: Bool {
        offlineOnly || losslessOnly || favoritesOnly
    }

    public mutating func clearFilters() {
        offlineOnly = false
        losslessOnly = false
        favoritesOnly = false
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

/// Horizontal sort and filter chip bar supporting Dynamic Type and WCAG AA contrast.
public struct FilterChipsBar: View {
    @Binding private var filterState: LibraryFilterState
    private let showSortMenu: Bool

    public init(
        filterState: Binding<LibraryFilterState>,
        showSortMenu: Bool = true
    ) {
        self._filterState = filterState
        self.showSortMenu = showSortMenu
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FilterChipButton(
                    title: "Offline Only",
                    systemImage: filterState.offlineOnly ? "arrow.down.circle.fill" : "arrow.down.circle",
                    isSelected: filterState.offlineOnly
                ) {
                    filterState.offlineOnly.toggle()
                }

                FilterChipButton(
                    title: "Lossless Only",
                    systemImage: "waveform",
                    isSelected: filterState.losslessOnly
                ) {
                    filterState.losslessOnly.toggle()
                }

                FilterChipButton(
                    title: "Favorites",
                    systemImage: filterState.favoritesOnly ? "heart.fill" : "heart",
                    isSelected: filterState.favoritesOnly
                ) {
                    filterState.favoritesOnly.toggle()
                }

                if showSortMenu {
                    sortMenuChip
                }

                if filterState.hasActiveFilters {
                    Button {
                        filterState.clearFilters()
                    } label: {
                        Label("Clear", systemImage: "xmark.circle.fill")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .foregroundStyle(.secondary)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear active filters")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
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
                            Image(systemName: filterState.sortAscending ? "chevron.up" : "chevron.down")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                Text("Sort: \(filterState.sortOption.rawValue)")
                    .lineLimit(1)
                Image(systemName: filterState.sortAscending ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .foregroundStyle(.primary)
            .background(Color(.secondarySystemFill), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            )
        }
        .accessibilityLabel("Sort by \(filterState.sortOption.rawValue)")
    }
}

/// High-contrast capsule chip button.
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
            .foregroundStyle(isSelected ? Color(.systemBackground) : .primary)
            .background(
                isSelected ? Color.accentColor : Color(.secondarySystemFill),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSelected ? Color.clear : Color.primary.opacity(0.12),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

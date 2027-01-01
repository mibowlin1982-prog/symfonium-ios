import AudioEngine
import Core
import Indexer
import SwiftUI
import UIKit

/// Formatting helpers shared across Library tabs and detail screens.
public enum LibraryFormatters {
    /// Formats a track duration as `mm:ss` or `h:mm:ss`.
    public static func trackDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Formats a total collection duration in Traditional Chinese (e.g., `1 小時 24 分鐘` or `42 分鐘`).
    public static func totalDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int((seconds / 60.0).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 && minutes > 0 {
            return "\(hours) 小時 \(minutes) 分鐘"
        } else if hours > 0 {
            return "\(hours) 小時"
        } else if minutes > 0 {
            return "\(minutes) 分鐘"
        } else {
            return "\(max(0, Int(seconds.rounded()))) 秒"
        }
    }

    public static func safeTrackTitle(_ track: Track) -> String {
        let trimmed = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知歌曲" : trimmed
    }

    public static func safeArtistName(_ track: Track) -> String {
        let trimmed = track.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知演出者" : trimmed
    }

    public static func safeAlbumTitle(_ title: String?) -> String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知專輯" : trimmed
    }

    public static func safeAlbumArtist(_ artist: String?) -> String {
        let trimmed = (artist ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知演出者" : trimmed
    }
}

/// Typed navigation destinations inside Library `NavigationStack` containers.
public enum LibraryNavDestination: Hashable, Sendable {
    case album(AlbumSummary)
    case artist(ArtistSummary)
    case folders
}

/// Five-icon action bar matching the Symfonium `所有專輯` screenshot:
/// Play all, Shuffle, Play next, Add to queue, Mix.
public struct LibraryActionRow: View {
    public var isDisabled: Bool
    public var onPlayAll: () -> Void
    public var onShuffle: () -> Void
    public var onPlayNext: () -> Void
    public var onAddToQueue: () -> Void
    public var onMix: () -> Void

    public init(
        isDisabled: Bool = false,
        onPlayAll: @escaping () -> Void,
        onShuffle: @escaping () -> Void,
        onPlayNext: @escaping () -> Void,
        onAddToQueue: @escaping () -> Void,
        onMix: @escaping () -> Void
    ) {
        self.isDisabled = isDisabled
        self.onPlayAll = onPlayAll
        self.onShuffle = onShuffle
        self.onPlayNext = onPlayNext
        self.onAddToQueue = onAddToQueue
        self.onMix = onMix
    }

    public var body: some View {
        HStack(spacing: 0) {
            actionIcon("play.circle", label: "全部播放", action: onPlayAll)
            actionIcon("shuffle", label: "隨機播放", action: onShuffle)
            actionIcon("text.line.first.and.arrowtriangle.forward", label: "下一首播放", action: onPlayNext)
            actionIcon("text.line.last.and.arrowtriangle.forward", label: "加入佇列", action: onAddToQueue)
            actionIcon("wand.and.stars", label: "混音播放", action: onMix)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .opacity(isDisabled ? 0.38 : 1.0)
        .allowsHitTesting(!isDisabled)
    }

    private func actionIcon(
        _ systemImage: String,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.primary.opacity(0.85))
                .frame(maxWidth: .infinity, minHeight: 42)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Action bar displayed when multi-select mode is active in Library views.
public struct LibraryMultiSelectBar: View {
    public let selectedCount: Int
    public var onSelectAll: () -> Void
    public var onPlay: () -> Void
    public var onPlayNext: () -> Void
    public var onAddToQueue: () -> Void
    public var onAddToPlaylist: (() -> Void)?
    public var onCancel: () -> Void

    public init(
        selectedCount: Int,
        onSelectAll: @escaping () -> Void,
        onPlay: @escaping () -> Void,
        onPlayNext: @escaping () -> Void,
        onAddToQueue: @escaping () -> Void,
        onAddToPlaylist: (() -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.selectedCount = selectedCount
        self.onSelectAll = onSelectAll
        self.onPlay = onPlay
        self.onPlayNext = onPlayNext
        self.onAddToQueue = onAddToQueue
        self.onAddToPlaylist = onAddToPlaylist
        self.onCancel = onCancel
    }

    public var body: some View {
        HStack(spacing: 10) {
            Text("已選 \(selectedCount) 項")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button("全選", action: onSelectAll)
                .font(.caption.weight(.semibold))
                .foregroundStyle(OlienPalette.primaryAccent)

            iconButton("play.fill", label: "播放已選項目", action: onPlay)
            iconButton("text.line.first.and.arrowtriangle.forward", label: "下一首播放", action: onPlayNext)
            iconButton("text.line.last.and.arrowtriangle.forward", label: "加入佇列", action: onAddToQueue)
            if let onAddToPlaylist {
                iconButton("music.note.list", label: "加入播放清單", action: onAddToPlaylist)
            }

            Button("完成", action: onCancel)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(OlienPalette.primaryAccent)
                .padding(.leading, 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous)
                .fill(OlienPalette.surface)
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    private func iconButton(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(selectedCount > 0 ? OlienPalette.primaryAccent : Color.secondary.opacity(0.5))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(selectedCount == 0)
        .accessibilityLabel(label)
    }
}

/// Floating Symfonium-style pill action bar anchored above the MiniPlayer during song multi-select.
public struct FloatingTrackSelectionBar: View {
    public let selectedCount: Int
    public let totalCount: Int
    public var onSelectAllToggle: () -> Void
    public var onPlay: () -> Void
    public var onPlayNext: () -> Void
    public var onAddToQueue: () -> Void
    public var onAddToPlaylist: () -> Void
    public var onToggleFavorite: (() -> Void)?
    public var onCancel: () -> Void

    public init(
        selectedCount: Int,
        totalCount: Int,
        onSelectAllToggle: @escaping () -> Void,
        onPlay: @escaping () -> Void,
        onPlayNext: @escaping () -> Void,
        onAddToQueue: @escaping () -> Void,
        onAddToPlaylist: @escaping () -> Void,
        onToggleFavorite: (() -> Void)? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.selectedCount = selectedCount
        self.totalCount = totalCount
        self.onSelectAllToggle = onSelectAllToggle
        self.onPlay = onPlay
        self.onPlayNext = onPlayNext
        self.onAddToQueue = onAddToQueue
        self.onAddToPlaylist = onAddToPlaylist
        self.onToggleFavorite = onToggleFavorite
        self.onCancel = onCancel
    }

    private var hasSelection: Bool { selectedCount > 0 }
    private var isAllSelected: Bool { totalCount > 0 && selectedCount >= totalCount }

    public var body: some View {
        HStack(spacing: 4) {
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(OlienPalette.quickActionForeground)
                    .frame(width: 34, height: 34)
                    .background(OlienPalette.quickActionFill, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("清除選取項目")

            Text("\(selectedCount)/\(totalCount)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 6)

            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1, height: 22)
                .padding(.horizontal, 2)

            actionIcon("play.fill", label: "播放已選歌曲", action: onPlay)
            actionIcon("text.line.first.and.arrowtriangle.forward", label: "下一首播放", action: onPlayNext)
            actionIcon("text.line.last.and.arrowtriangle.forward", label: "加入佇列", action: onAddToQueue)
            actionIcon(
                "music.note.list",
                label: "加入到播放清單",
                tint: hasSelection ? OlienPalette.primaryAccent : Color.secondary.opacity(0.42),
                action: onAddToPlaylist
            )

            if let onToggleFavorite {
                actionIcon("heart", label: "加入最愛", action: onToggleFavorite)
            }

            Menu {
                Button(action: onAddToPlaylist) {
                    Label("加入到播放清單", systemImage: "music.note.list")
                }
                .disabled(!hasSelection)

                if let onToggleFavorite {
                    Button(action: onToggleFavorite) {
                        Label("加入最愛", systemImage: "heart")
                    }
                    .disabled(!hasSelection)
                }

                Divider()

                Button(action: onSelectAllToggle) {
                    Label(
                        isAllSelected ? "取消全選" : "全選（\(totalCount) 首）",
                        systemImage: isAllSelected ? "circle" : "checkmark.circle"
                    )
                }

                Button(role: .destructive, action: onCancel) {
                    Label("清除選取項目", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 32, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多選取操作")
        }
        .padding(.leading, 8)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .background(
            Capsule(style: .continuous)
                .fill(OlienPalette.surfaceElevated)
                .shadow(color: Color.black.opacity(0.42), radius: 14, x: 0, y: 6)
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.9)
        )
        .padding(.horizontal, 10)
        .padding(.bottom, 2)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func actionIcon(
        _ systemImage: String,
        label: String,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint ?? (hasSelection ? Color.primary : Color.secondary.opacity(0.42)))
                .frame(width: 32, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasSelection)
        .accessibilityLabel(label)
    }
}

/// Reusable song row displaying thumbnail, metadata, duration, heart button, and overflow menu.
public struct LibraryTrackRow: View {
    public let track: Track
    public let artworkHash: String
    public var trackNumber: Int?
    public var showArtwork: Bool
    public var showAlbumInSubtitle: Bool
    public var showQualityBadge: Bool
    public var isCurrentlyPlaying: Bool
    public var isMultiSelecting: Bool
    public var isSelected: Bool
    public var onTap: () -> Void
    public var onLongPress: (() -> Void)?
    public var onToggleFavorite: () -> Void
    public var onPlayNext: () -> Void
    public var onAddToQueue: () -> Void
    public var onAddToPlaylist: (() -> Void)?
    public var onGoToAlbum: (() -> Void)?
    public var onGoToArtist: (() -> Void)?

    public init(
        track: Track,
        artworkHash: String,
        trackNumber: Int? = nil,
        showArtwork: Bool = true,
        showAlbumInSubtitle: Bool = true,
        showQualityBadge: Bool = false,
        isCurrentlyPlaying: Bool = false,
        isMultiSelecting: Bool = false,
        isSelected: Bool = false,
        onTap: @escaping () -> Void,
        onLongPress: (() -> Void)? = nil,
        onToggleFavorite: @escaping () -> Void,
        onPlayNext: @escaping () -> Void,
        onAddToQueue: @escaping () -> Void,
        onAddToPlaylist: (() -> Void)? = nil,
        onGoToAlbum: (() -> Void)? = nil,
        onGoToArtist: (() -> Void)? = nil
    ) {
        self.track = track
        self.artworkHash = artworkHash
        self.trackNumber = trackNumber
        self.showArtwork = showArtwork
        self.showAlbumInSubtitle = showAlbumInSubtitle
        self.showQualityBadge = showQualityBadge
        self.isCurrentlyPlaying = isCurrentlyPlaying
        self.isMultiSelecting = isMultiSelecting
        self.isSelected = isSelected
        self.onTap = onTap
        self.onLongPress = onLongPress
        self.onToggleFavorite = onToggleFavorite
        self.onPlayNext = onPlayNext
        self.onAddToQueue = onAddToQueue
        self.onAddToPlaylist = onAddToPlaylist
        self.onGoToAlbum = onGoToAlbum
        self.onGoToArtist = onGoToArtist
    }

    public var body: some View {
        HStack(spacing: 12) {
            primaryInteractiveContent

            if !isMultiSelecting {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(LibraryFormatters.trackDuration(track.duration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Button(action: onToggleFavorite) {
                        Image(systemName: track.isFavorite ? "heart.fill" : "heart")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(track.isFavorite ? OlienPalette.favoriteTint : Color.secondary.opacity(0.6))
                            .frame(width: 24, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(track.isFavorite ? "取消最愛" : "加入最愛")
                }

                Menu {
                    Button {
                        onTap()
                    } label: {
                        Label("立即播放", systemImage: "play.fill")
                    }
                    Button(action: onPlayNext) {
                        Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Button(action: onAddToQueue) {
                        Label("加入佇列", systemImage: "text.line.last.and.arrowtriangle.forward")
                    }
                    if let onAddToPlaylist {
                        Button(action: onAddToPlaylist) {
                            Label("加入播放清單", systemImage: "music.note.list")
                        }
                    }
                    Button(action: onToggleFavorite) {
                        Label(
                            track.isFavorite ? "取消最愛" : "加入最愛",
                            systemImage: track.isFavorite ? "heart.slash" : "heart"
                        )
                    }
                    if let onLongPress {
                        Divider()
                        Button(action: onLongPress) {
                            Label("多選歌曲", systemImage: "checklist")
                        }
                    }
                    if let onGoToAlbum {
                        Divider()
                        Button(action: onGoToAlbum) {
                            Label("前往專輯", systemImage: "record.circle")
                        }
                    }
                    if let onGoToArtist {
                        Button(action: onGoToArtist) {
                            Label("前往演出者", systemImage: "person")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 42)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("更多選項")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(
            isSelected
                ? OlienPalette.tabSelectedPill.opacity(0.55)
                : (isCurrentlyPlaying ? OlienPalette.surface.opacity(0.55) : Color.clear)
        )
    }

    @ViewBuilder
    private var primaryInteractiveContent: some View {
        let base = HStack(spacing: 12) {
            if isMultiSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundStyle(isSelected ? OlienPalette.primaryAccent : .secondary)
                    .frame(width: 26)
            }

            if showArtwork {
                ZStack {
                    ArtworkImageView(
                        artworkHash: artworkHash,
                        fallbackTitle: track.albumTitle ?? track.title,
                        size: .grid300,
                        cornerRadius: OlienRadius.small
                    )
                    .frame(width: 50, height: 50)

                    if isCurrentlyPlaying {
                        RoundedRectangle(cornerRadius: OlienRadius.small, style: .continuous)
                            .fill(Color.black.opacity(0.38))
                            .frame(width: 50, height: 50)
                        Image(systemName: "waveform")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            } else if let trackNumber {
                Group {
                    if isCurrentlyPlaying {
                        Image(systemName: "waveform")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(OlienPalette.primaryAccent)
                    } else {
                        Text("\(trackNumber)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 26, alignment: .center)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(LibraryFormatters.safeTrackTitle(track))
                    .font(.body.weight(isCurrentlyPlaying ? .semibold : .medium))
                    .foregroundStyle(isCurrentlyPlaying ? OlienPalette.primaryAccent : .primary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if track.isOfflineAvailable {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                }

                if showQualityBadge {
                    Text(track.formattedQualityBadge)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(OlienPalette.surface, in: Capsule())
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)
        }
        .contentShape(Rectangle())

        if !isMultiSelecting, let onLongPress {
            base
                .onTapGesture(perform: onTap)
                .onLongPressGesture(minimumDuration: 0.42) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    onLongPress()
                }
        } else {
            base
                .onTapGesture(perform: onTap)
        }
    }

    private var subtitleText: String {
        let artist = LibraryFormatters.safeArtistName(track)
        if showAlbumInSubtitle, let album = track.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !album.isEmpty {
            return "\(artist) • \(album)"
        }
        return artist
    }
}

/// Consistent subtle toast banner shown after queueing/shuffle actions.
public struct LibraryToastBanner: View {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.82), in: Capsule())
            .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
            .padding(.bottom, 118)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Compact live scanning progress banner displayed at the top of Library tabs while indexing runs.
public struct LibraryScanningBanner: View {
    @Environment(AppEnvironment.self) private var env

    public init() {}

    private var activeScan: (name: String, state: ScanState)? {
        for server in env.servers {
            if let state = env.scanStates[server.id], state.isScanning {
                return (server.name, state)
            }
        }
        return nil
    }

    public var body: some View {
        if let active = activeScan {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text("正在掃描 \(active.name)…（可先行播放已載入歌曲）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if case let .scanning(done, total) = active.state {
                        if let total, total > 0 {
                            Text("已處理 \(done) / \(total) 首")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("已處理 \(done) 個項目")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous)
                    .fill(OlienPalette.surface)
            )
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// Clean empty-state card styled with Olein Player palette.
public struct LibraryEmptyStateView: View {
    public let systemImage: String
    public let title: String
    public let message: String
    public var buttonTitle: String?
    public var action: (() -> Void)?

    public init(
        systemImage: String,
        title: String,
        message: String,
        buttonTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.buttonTitle = buttonTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(OlienPalette.primaryAccent.opacity(0.75))
                .frame(width: 72, height: 72)
                .background(Circle().fill(OlienPalette.surface))

            Text(title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            if let buttonTitle, let action {
                Button(action: action) {
                    Text(buttonTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(OlienPalette.quickActionForeground)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(OlienPalette.quickActionFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 48)
    }
}

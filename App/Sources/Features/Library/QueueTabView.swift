import AudioEngine
import Core
import Indexer
import SwiftUI

/// Primary `佇列` tab view displaying `AudioPlayerEngine.queue` with drag-reorder,
/// swipe-remove, clear queue, shuffle/repeat toggles, and now-playing highlight.
public struct QueueTabView: View {
    @Environment(AppEnvironment.self) private var env

    public var onOpenSettings: (() -> Void)?
    public var onOpenSearch: (() -> Void)?
    public var onOpenCast: (() -> Void)?

    @State private var editMode: EditMode = .inactive
    @State private var isShowingClearConfirmation: Bool = false
    @State private var isPresentingSearch: Bool = false

    public init(
        onOpenSettings: (() -> Void)? = nil,
        onOpenSearch: (() -> Void)? = nil,
        onOpenCast: (() -> Void)? = nil
    ) {
        self.onOpenSettings = onOpenSettings
        self.onOpenSearch = onOpenSearch
        self.onOpenCast = onOpenCast
    }

    private var queue: PlaybackQueue {
        env.playerEngine.queue
    }

    private var totalDurationText: String {
        let total = queue.items.reduce(0.0) { $0 + max(0, $1.track.duration) }
        return LibraryFormatters.totalDuration(total)
    }

    private var repeatIconName: String {
        switch queue.repeatMode {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    private var repeatLabel: String {
        switch queue.repeatMode {
        case .off: return "重複：關閉"
        case .all: return "重複：全部"
        case .one: return "重複：單曲"
        }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TopActionBar(
                    title: "佇列",
                    systemImage: "list.bullet",
                    onFilter: nil,
                    onCast: onOpenCast,
                    onSearch: {
                        if let onOpenSearch {
                            onOpenSearch()
                        } else {
                            isPresentingSearch = true
                        }
                    },
                    onSettings: onOpenSettings
                )

                controlsBar

                if queue.isEmpty {
                    LibraryEmptyStateView(
                        systemImage: "list.bullet.rectangle",
                        title: "播放佇列是空的",
                        message: "從首頁、專輯或歌曲選擇音樂加入佇列，或立即開始隨機混音。",
                        buttonTitle: "隨機混音播放",
                        action: {
                            Task {
                                let tracks = await env.randomTracks(limit: 50)
                                guard !tracks.isEmpty else { return }
                                await env.play(tracks: tracks, startIndex: 0)
                            }
                        }
                    )
                } else {
                    queueList
                }
            }
            .background(OleinPalette.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $isPresentingSearch) {
                SearchView(onDismiss: { isPresentingSearch = false })
            }
            .confirmationDialog(
                "確定要清除整個播放佇列嗎？",
                isPresented: $isShowingClearConfirmation,
                titleVisibility: .visible
            ) {
                Button("清除佇列", role: .destructive) {
                    env.playerEngine.stop()
                    queue.clear()
                    editMode = .inactive
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if queue.isEmpty {
                    Text("0 首歌曲")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                } else {
                    let currentPos = (queue.currentIndex ?? 0) + 1
                    Text("正在播放 \(currentPos) / \(queue.count)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("總長 \(totalDurationText)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 6)

            Button {
                Task {
                    _ = await env.cycleShuffleModeWithSmartRecommendation()
                }
            } label: {
                Group {
                    if queue.shuffleMode == .smart {
                        HStack(spacing: 1) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 13, weight: .semibold))
                            Image(systemName: "sparkle")
                                .font(.system(size: 8.5, weight: .bold))
                                .offset(y: -3.5)
                        }
                    } else {
                        Image(systemName: "shuffle")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
                .foregroundStyle(queue.isShuffled ? OleinPalette.quickActionForeground : .secondary)
                .frame(width: queue.shuffleMode == .smart ? 40 : 36, height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(queue.isShuffled ? OleinPalette.quickActionFill : OleinPalette.surface)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                queue.shuffleMode == .smart
                    ? "智慧隨機播放"
                    : (queue.shuffleMode == .queue ? "隨機播放：目前佇列" : "開啟隨機播放")
            )

            Button {
                _ = queue.cycleRepeatMode()
            } label: {
                Image(systemName: repeatIconName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(queue.repeatMode != .off ? OleinPalette.quickActionForeground : .secondary)
                    .frame(width: 36, height: 36)
                    .background(
                        Circle().fill(queue.repeatMode != .off ? OleinPalette.quickActionFill : OleinPalette.surface)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(repeatLabel)

            if !queue.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        editMode = (editMode == .active) ? .inactive : .active
                    }
                } label: {
                    Text(editMode == .active ? "完成" : "排序")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(editMode == .active ? OleinPalette.quickActionForeground : .primary)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(
                            Capsule().fill(editMode == .active ? OleinPalette.quickActionFill : OleinPalette.surface)
                        )
                }
                .buttonStyle(.plain)

                Button(role: .destructive) {
                    isShowingClearConfirmation = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(OleinPalette.settingsAccent)
                        .frame(width: 36, height: 36)
                        .background(Circle().fill(OleinPalette.surface))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除佇列")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var queueList: some View {
        List {
            ForEach(Array(queue.items.enumerated()), id: \.element.id) { index, item in
                let isCurrent = index == queue.currentIndex
                queueRow(item: item, index: index, isCurrent: isCurrent)
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    .listRowBackground(
                        isCurrent
                            ? OleinPalette.tabSelectedPill.opacity(0.65)
                            : Color.clear
                    )
                    .listRowSeparatorTint(Color.primary.opacity(0.08))
            }
            .onMove { source, destination in
                queue.move(fromOffsets: source, toOffset: destination)
            }
            .onDelete { offsets in
                for index in offsets.sorted(by: >) {
                    queue.remove(at: index)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.editMode, $editMode)
        .contentMargins(.bottom, 118, for: .scrollContent)
    }

    private func queueRow(item: QueueItem, index: Int, isCurrent: Bool) -> some View {
        Button {
            guard editMode != .active else { return }
            _ = queue.jump(to: index)
            Task {
                await env.playerEngine.play()
                await env.updateNowPlayingThemeAndArtwork(for: item.track)
            }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    ArtworkImageView(
                        artworkHash: env.effectiveArtworkHash(for: item.track),
                        fallbackTitle: item.track.albumTitle ?? item.track.title,
                        size: .grid300,
                        cornerRadius: OleinRadius.small
                    )
                    .frame(width: 48, height: 48)

                    if isCurrent {
                        RoundedRectangle(cornerRadius: OleinRadius.small, style: .continuous)
                            .fill(Color.black.opacity(0.38))
                            .frame(width: 48, height: 48)
                        Image(systemName: "waveform")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(LibraryFormatters.safeTrackTitle(item.track))
                            .font(.body.weight(isCurrent ? .semibold : .medium))
                            .foregroundStyle(isCurrent ? OleinPalette.primaryAccent : .primary)
                            .lineLimit(1)

                        if item.isUpNextInjected {
                            Text("下一首")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .foregroundStyle(OleinPalette.quickActionForeground)
                                .background(OleinPalette.quickActionFill, in: Capsule())
                        }
                    }

                    Text(LibraryFormatters.safeArtistName(item.track))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                Text(LibraryFormatters.trackDuration(item.track.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

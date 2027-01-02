import AudioEngine
import Core
import SwiftUI

/// Interactive Up Next queue sheet supporting drag-to-reorder, tap-to-jump,
/// swipe-to-remove, shuffle/repeat controls, and clear queue.
public struct QueueSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env: AppEnvironment?

    @Bindable public var engine: AudioPlayerEngine
    public var themeEngine: OleinThemeEngine
    public var artworkURLProvider: (@Sendable (Track) -> URL?)?
    public var warmPalette: PlayerWarmPalette?

    public init(
        engine: AudioPlayerEngine,
        themeEngine: OleinThemeEngine,
        artworkURLProvider: (@Sendable (Track) -> URL?)? = nil,
        warmPalette: PlayerWarmPalette? = nil
    ) {
        self.engine = engine
        self.themeEngine = themeEngine
        self.artworkURLProvider = artworkURLProvider
        self.warmPalette = warmPalette
    }

    private var queue: PlaybackQueue {
        engine.queue
    }

    private var palette: PlayerWarmPalette {
        warmPalette ?? PlayerWarmPalette.fromThemeEngine(themeEngine)
    }

    private var queueTitle: String {
        guard let idx = queue.currentIndex, !queue.isEmpty else {
            return "播放佇列"
        }
        return "正在播放 \(idx + 1) / \(queue.count)"
    }

    private var totalDurationText: String {
        let total = queue.items.reduce(0.0) { $0 + max(0, $1.track.duration) }
        return PlayerTimeFormatter.formatDuration(total)
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                palette.backgroundGradient
                    .ignoresSafeArea()

                if queue.isEmpty {
                    emptyQueueState
                } else {
                    queueList
                }
            }
            .navigationTitle(queueTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") {
                        dismiss()
                    }
                    .foregroundStyle(palette.inkPrimary.swiftUIColor)
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task {
                            if let env {
                                _ = await env.cycleShuffleModeWithSmartRecommendation()
                            } else {
                                _ = queue.cycleShuffleMode()
                            }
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
                                    .font(.system(size: 15, weight: .semibold))
                            }
                        }
                        .foregroundStyle(
                            queue.isShuffled
                                ? palette.surfacePill.swiftUIColor
                                : palette.inkSecondary.swiftUIColor
                        )
                        .padding(.horizontal, queue.shuffleMode == .smart ? 5 : 4)
                        .frame(minWidth: 28, minHeight: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(queue.isShuffled ? palette.inkPrimary.swiftUIColor : Color.clear)
                        )
                    }
                    .accessibilityLabel(
                        queue.shuffleMode == .smart
                            ? "智慧隨機播放"
                            : (queue.shuffleMode == .queue ? "隨機播放：目前佇列" : "開啟隨機播放")
                    )

                    Button {
                        queue.cycleRepeatMode()
                    } label: {
                        Image(systemName: repeatIconName)
                            .foregroundStyle(
                                queue.repeatMode != .off
                                    ? palette.accent.swiftUIColor
                                    : palette.inkSecondary.swiftUIColor
                            )
                    }
                    .accessibilityLabel("重複模式：\(queue.repeatMode.rawValue)")

                    if !queue.isEmpty {
                        Button(role: .destructive) {
                            engine.stop()
                            queue.clear()
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(palette.inkSecondary.swiftUIColor)
                        }
                        .accessibilityLabel("清空佇列")
                    }
                }
            }
        }
    }

    private var repeatIconName: String {
        switch queue.repeatMode {
        case .off, .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    private var queueList: some View {
        List {
            Section {
                HStack {
                    Text("\(queue.count) 首曲目")
                    Text("•")
                    Text(totalDurationText)
                    Spacer()
                    EditButton()
                        .foregroundStyle(palette.accent.swiftUIColor)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.inkSecondary.swiftUIColor)
                .listRowBackground(Color.clear)
            }

            Section {
                ForEach(Array(queue.items.enumerated()), id: \.element.id) { index, item in
                    queueRow(item: item, index: index)
                        .listRowBackground(
                            index == queue.currentIndex
                                ? palette.surfacePill.swiftUIColor
                                : palette.surfacePill.swiftUIColor.opacity(0.45)
                        )
                        .listRowSeparatorTint(palette.inkSecondary.swiftUIColor.opacity(0.18))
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
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func queueRow(item: QueueItem, index: Int) -> some View {
        let isCurrent = index == queue.currentIndex
        Button {
            _ = queue.jump(to: index)
            Task {
                await engine.play()
            }
        } label: {
            HStack(spacing: 12) {
                PlayerArtworkThumbnail(
                    track: item.track,
                    artworkURL: artworkURLProvider?(item.track),
                    size: 46,
                    cornerRadius: 8
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if isCurrent {
                            Image(systemName: "waveform")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(palette.accent.swiftUIColor)
                        }

                        Text(TrackDisplayHelper.displayTitle(for: item.track))
                            .font(.subheadline.weight(isCurrent ? .bold : .medium))
                            .foregroundStyle(
                                isCurrent
                                    ? palette.accent.swiftUIColor
                                    : palette.inkPrimary.swiftUIColor
                            )
                            .lineLimit(1)

                        if item.isUpNextInjected {
                            Text("下一首")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.accent.swiftUIColor.opacity(0.16))
                                .foregroundStyle(palette.accent.swiftUIColor)
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 4) {
                        Text(TrackDisplayHelper.displayArtist(for: item.track))
                        if let album = item.track.albumTitle, !album.isEmpty {
                            Text("•")
                            Text(album)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(palette.inkSecondary.swiftUIColor)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                Text(PlayerTimeFormatter.formatTimestamp(item.track.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.inkSecondary.swiftUIColor)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private var emptyQueueState: some View {
        ContentUnavailableView {
            Label("佇列是空的", systemImage: "list.bullet")
                .foregroundStyle(palette.inkPrimary.swiftUIColor)
        } description: {
            Text("從媒體庫選擇專輯或歌曲即可開始播放。")
                .foregroundStyle(palette.inkSecondary.swiftUIColor)
        }
    }
}

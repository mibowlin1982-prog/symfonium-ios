import AudioEngine
import Core
import SwiftUI

/// Interactive Up Next queue sheet supporting drag-to-reorder, tap-to-jump,
/// swipe-to-remove, shuffle/repeat controls, and clear queue.
public struct QueueSheet: View {
    @Environment(\.dismiss) private var dismiss

    @Bindable public var engine: AudioPlayerEngine
    public var themeEngine: SymfoniumThemeEngine
    public var artworkURLProvider: (@Sendable (Track) -> URL?)?

    public init(
        engine: AudioPlayerEngine,
        themeEngine: SymfoniumThemeEngine,
        artworkURLProvider: (@Sendable (Track) -> URL?)? = nil
    ) {
        self.engine = engine
        self.themeEngine = themeEngine
        self.artworkURLProvider = artworkURLProvider
    }

    private var queue: PlaybackQueue {
        engine.queue
    }

    private var totalDurationText: String {
        let total = queue.items.reduce(0.0) { $0 + max(0, $1.track.duration) }
        return PlayerTimeFormatter.formatDuration(total)
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                themeEngine.backgroundGradient
                    .ignoresSafeArea()

                if queue.isEmpty {
                    emptyQueueState
                } else {
                    queueList
                }
            }
            .navigationTitle("Playing Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                    .foregroundStyle(themeEngine.foregroundPrimary)
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        queue.toggleShuffle()
                    } label: {
                        Image(systemName: "shuffle")
                            .foregroundStyle(
                                queue.isShuffled
                                    ? themeEngine.surfaceAccentColor
                                    : themeEngine.foregroundSecondary
                            )
                    }
                    .accessibilityLabel(queue.isShuffled ? "Disable Shuffle" : "Enable Shuffle")

                    Button {
                        queue.cycleRepeatMode()
                    } label: {
                        Image(systemName: repeatIconName)
                            .foregroundStyle(
                                queue.repeatMode != .off
                                    ? themeEngine.surfaceAccentColor
                                    : themeEngine.foregroundSecondary
                            )
                    }
                    .accessibilityLabel("Repeat Mode: \(queue.repeatMode.rawValue)")

                    if !queue.isEmpty {
                        Button(role: .destructive) {
                            engine.stop()
                            queue.clear()
                        } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(themeEngine.foregroundSecondary)
                        }
                        .accessibilityLabel("Clear Queue")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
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
                    Text("\(queue.count) tracks")
                    Text("•")
                    Text(totalDurationText)
                    Spacer()
                    EditButton()
                        .foregroundStyle(themeEngine.surfaceAccentColor)
                }
                .font(.caption)
                .foregroundStyle(themeEngine.foregroundSecondary)
                .listRowBackground(Color.clear)
            }

            Section {
                ForEach(Array(queue.items.enumerated()), id: \.element.id) { index, item in
                    queueRow(item: item, index: index)
                        .listRowBackground(
                            index == queue.currentIndex
                                ? themeEngine.surfaceAccentColor.opacity(0.18)
                                : Color.white.opacity(0.04)
                        )
                        .listRowSeparatorTint(Color.white.opacity(0.1))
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
                    size: 44,
                    cornerRadius: 6
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if isCurrent {
                            Image(systemName: "waveform")
                                .font(.caption2)
                                .foregroundStyle(themeEngine.surfaceAccentColor)
                        }

                        Text(TrackDisplayHelper.displayTitle(for: item.track))
                            .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(
                                isCurrent
                                    ? themeEngine.surfaceAccentColor
                                    : themeEngine.foregroundPrimary
                            )
                            .lineLimit(1)

                        if item.isUpNextInjected {
                            Text("NEXT")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(themeEngine.surfaceAccentColor.opacity(0.25))
                                .foregroundStyle(themeEngine.surfaceAccentColor)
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
                    .foregroundStyle(themeEngine.foregroundSecondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                Text(PlayerTimeFormatter.formatTimestamp(item.track.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(themeEngine.foregroundSecondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private var emptyQueueState: some View {
        ContentUnavailableView {
            Label("Queue is Empty", systemImage: "list.bullet")
                .foregroundStyle(themeEngine.foregroundPrimary)
        } description: {
            Text("Select an album, playlist, or track from your library to start listening.")
                .foregroundStyle(themeEngine.foregroundSecondary)
        }
    }
}

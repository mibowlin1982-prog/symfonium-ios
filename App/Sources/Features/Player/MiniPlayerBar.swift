import AudioEngine
import Core
import SwiftUI
import UIKit

/// Shared time formatting helpers for player views.
public enum PlayerTimeFormatter {
    public static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    public static func formatRemaining(_ elapsed: TimeInterval, duration: TimeInterval) -> String {
        let remaining = max(0, duration - elapsed)
        return "-\(formatTimestamp(remaining))"
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int(seconds.rounded(.down)) / 60)
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours) hr \(minutes) min"
        }
        return "\(minutes) min"
    }
}

/// Ensures metadata tags are always preferred over raw filenames in player views.
public enum TrackDisplayHelper {
    public static func displayTitle(for track: Track) -> String {
        let trimmed = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown Track" : trimmed
    }

    public static func displayArtist(for track: Track) -> String {
        let trimmed = track.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Unknown Artist" : trimmed
    }

    public static func initials(for track: Track) -> String {
        let source = (track.albumTitle?.isEmpty == false ? track.albumTitle : nil) ?? displayTitle(for: track)
        let words = source.split(separator: " ")
        let letters = words.prefix(2).compactMap { $0.first }
        let result = String(letters).uppercased()
        return result.isEmpty ? "♪" : result
    }
}

/// Off-main-thread thumbnail loader with monogram fallback.
public struct PlayerArtworkThumbnail: View {
    public let track: Track
    public let artworkURL: URL?
    public let size: CGFloat
    public let cornerRadius: CGFloat

    @State private var loadedImage: UIImage?

    public init(
        track: Track,
        artworkURL: URL?,
        size: CGFloat = 44,
        cornerRadius: CGFloat = 8
    ) {
        self.track = track
        self.artworkURL = artworkURL
        self.size = size
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        Group {
            if let loadedImage {
                Image(uiImage: loadedImage)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.18),
                            Color.white.opacity(0.06)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Text(TrackDisplayHelper.initials(for: track))
                        .font(.system(size: max(12, size * 0.34), weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: artworkURL) {
            await loadArtworkOffMainThread()
        }
    }

    private func loadArtworkOffMainThread() async {
        guard let artworkURL else {
            loadedImage = nil
            return
        }
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let data = try? Data(contentsOf: artworkURL) else { return nil }
            return UIImage(data: data)
        }.value
        if !Task.isCancelled {
            loadedImage = image
        }
    }
}

/// Scrolling marquee label used in the Mini-Player when track titles exceed available width.
public struct MarqueeText: View {
    public let text: String
    public let font: Font
    public let color: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var offsetX: CGFloat = 0

    public init(text: String, font: Font, color: Color) {
        self.text = text
        self.font = font
        self.color = color
    }

    private var needsScroll: Bool {
        !reduceMotion && textWidth > containerWidth && containerWidth > 0
    }

    public var body: some View {
        GeometryReader { geometry in
            let available = geometry.size.width
            ZStack(alignment: .leading) {
                if needsScroll {
                    HStack(spacing: 36) {
                        labelView
                        labelView
                    }
                    .offset(x: offsetX)
                } else {
                    labelView
                        .lineLimit(1)
                }
            }
            .frame(width: available, alignment: .leading)
            .clipped()
            .onAppear {
                containerWidth = available
                restartAnimationIfNeeded()
            }
            .onChange(of: geometry.size.width) { _, newWidth in
                containerWidth = newWidth
                restartAnimationIfNeeded()
            }
            .onChange(of: text) { _, _ in
                offsetX = 0
                restartAnimationIfNeeded()
            }
        }
        .frame(height: 20)
        .accessibilityLabel(text)
    }

    private var labelView: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .fixedSize(horizontal: true, vertical: false)
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { textWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, newWidth in
                            textWidth = newWidth
                            restartAnimationIfNeeded()
                        }
                }
            )
    }

    private func restartAnimationIfNeeded() {
        offsetX = 0
        guard needsScroll else { return }
        let distance = textWidth + 36
        let duration = max(4.0, Double(distance) / 32.0)
        withAnimation(.linear(duration: duration).delay(1.2).repeatForever(autoreverses: false)) {
            offsetX = -distance
        }
    }
}

/// Persistent floating glass/tinted Mini-Player bar positioned above the `TabView`.
/// Supports horizontal swipe to skip tracks, tap to expand, and upward drag to expand.
public struct MiniPlayerBar: View {
    public var engine: AudioPlayerEngine
    public var themeEngine: SymfoniumThemeEngine
    public var artworkURLProvider: (@Sendable (Track) -> URL?)?
    public var onExpand: () -> Void

    @State private var horizontalDragOffset: CGFloat = 0

    public init(
        engine: AudioPlayerEngine,
        themeEngine: SymfoniumThemeEngine,
        artworkURLProvider: (@Sendable (Track) -> URL?)? = nil,
        onExpand: @escaping () -> Void
    ) {
        self.engine = engine
        self.themeEngine = themeEngine
        self.artworkURLProvider = artworkURLProvider
        self.onExpand = onExpand
    }

    private var progressFraction: Double {
        guard engine.duration > 0 else { return 0 }
        return min(max(engine.elapsedTime / engine.duration, 0), 1)
    }

    private var isPlayingOrBuffering: Bool {
        engine.playbackState == .playing || engine.playbackState == .buffering
    }

    public var body: some View {
        if let track = engine.currentTrack {
            VStack(spacing: 0) {
                // Thin top progress line
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.white.opacity(0.14))
                        Rectangle()
                            .fill(themeEngine.surfaceAccentColor)
                            .frame(width: proxy.size.width * progressFraction)
                    }
                }
                .frame(height: 2.5)

                HStack(spacing: 12) {
                    PlayerArtworkThumbnail(
                        track: track,
                        artworkURL: artworkURLProvider?(track),
                        size: 42,
                        cornerRadius: 8
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        MarqueeText(
                            text: TrackDisplayHelper.displayTitle(for: track),
                            font: .subheadline.weight(.semibold),
                            color: themeEngine.foregroundPrimary
                        )

                        HStack(spacing: 4) {
                            Text(TrackDisplayHelper.displayArtist(for: track))
                                .font(.caption)
                                .foregroundStyle(themeEngine.foregroundSecondary)
                                .lineLimit(1)

                            if engine.playbackState == .loading {
                                Text("• Waking NAS...")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(themeEngine.surfaceAccentColor)
                                    .lineLimit(1)
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 14) {
                        Button {
                            engine.togglePlayPause()
                        } label: {
                            Image(systemName: isPlayingOrBuffering ? "pause.fill" : "play.fill")
                                .font(.title3)
                                .foregroundStyle(themeEngine.foregroundPrimary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(isPlayingOrBuffering ? "Pause" : "Play")

                        Button {
                            Task { await engine.skipToNext() }
                        } label: {
                            Image(systemName: "forward.fill")
                                .font(.subheadline)
                                .foregroundStyle(themeEngine.foregroundSecondary)
                                .frame(width: 28, height: 32)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Next Track")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            }
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(themeEngine.surfaceAccentColor.opacity(0.14))
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.32), radius: 12, x: 0, y: 6)
            .offset(x: horizontalDragOffset)
            .contentShape(Rectangle())
            .onTapGesture {
                onExpand()
            }
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onChanged { value in
                        if abs(value.translation.width) > abs(value.translation.height) {
                            horizontalDragOffset = value.translation.width * 0.35
                        }
                    }
                    .onEnded { value in
                        let dx = value.translation.width
                        let dy = value.translation.height

                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            horizontalDragOffset = 0
                        }

                        if dy < -45 && abs(dy) > abs(dx) {
                            onExpand()
                        } else if dx < -55 {
                            Task { await engine.skipToNext() }
                        } else if dx > 55 {
                            Task { await engine.skipToPrevious() }
                        }
                    }
            )
            .padding(.horizontal, 10)
            .accessibilityElement(children: .contain)
            .accessibilityHint("Tap or swipe up to expand Now Playing. Swipe left or right to change tracks.")
        }
    }
}

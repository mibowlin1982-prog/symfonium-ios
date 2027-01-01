import Core
import Foundation
import Indexer
import Observation
import SwiftUI
import UIKit

/// Thread-safe in-memory image cache for thumbnail artwork across grids and rows.
final class ArtworkMemoryCache: @unchecked Sendable {
    static let shared = ArtworkMemoryCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 240
        cache.totalCostLimit = 64 * 1024 * 1024 // 64 MB
    }

    func image(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func setImage(_ image: UIImage, for key: String) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    func remove(hash: String) {
        cache.removeObject(forKey: "\(hash)_\(ArtworkSize.grid300.filenameSuffix)" as NSString)
        cache.removeObject(forKey: "\(hash)_\(ArtworkSize.nowPlaying1000.filenameSuffix)" as NSString)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// Broadcasts live artwork cache updates and manual pull-to-refresh invalidations
/// to all visible `ArtworkImageView` instances without requiring extra view parameters.
@MainActor
@Observable
public final class ArtworkRefreshCenter {
    public static let shared = ArtworkRefreshCenter()
    public private(set) var globalVersion: Int = 0
    private var perHashVersion: [String: Int] = [:]

    private init() {}

    public func version(for hash: String?) -> Int {
        guard let hash, !hash.isEmpty else { return globalVersion }
        return globalVersion &+ (perHashVersion[hash] ?? 0)
    }

    public func notifyCached(hash: String) {
        guard !hash.isEmpty else { return }
        ArtworkMemoryCache.shared.remove(hash: hash)
        perHashVersion[hash, default: 0] &+= 1
    }

    public func refreshAll() {
        ArtworkMemoryCache.shared.removeAll()
        globalVersion &+= 1
    }
}

/// Async off-main-thread cached artwork view with smooth monogram fallback.
public struct ArtworkImageView: View {
    public let artworkHash: String?
    public let fallbackTitle: String
    public var size: ArtworkSize
    public var cornerRadius: CGFloat
    public var urlProvider: (@Sendable () async -> URL?)?

    @State private var image: UIImage?
    @State private var loadedHash: String?

    public init(
        artworkHash: String?,
        fallbackTitle: String,
        size: ArtworkSize = .grid300,
        cornerRadius: CGFloat = OlienRadius.tile,
        urlProvider: (@Sendable () async -> URL?)? = nil
    ) {
        self.artworkHash = artworkHash
        self.fallbackTitle = fallbackTitle
        self.size = size
        self.cornerRadius = cornerRadius
        self.urlProvider = urlProvider
    }

    public var body: some View {
        // Lock layout to a strict 1:1 square so tall/wide covers (e.g. 8cm singles)
        // never distort grid rows, while `.scaledToFit()` preserves aspect ratio with zero cropping.
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    ZStack {
                        Color(.secondarySystemFill).opacity(0.65)
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    placeholderView
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .task(id: taskID) {
                await loadImage()
            }
    }

    private var taskID: String {
        let ver = ArtworkRefreshCenter.shared.version(for: artworkHash)
        return "\(artworkHash ?? "none")_\(size.filenameSuffix)_\(ver)"
    }

    private var placeholderView: some View {
        let palette = Self.placeholderColors(for: fallbackTitle)
        return ZStack {
            LinearGradient(
                colors: [palette.0, palette.1],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text(Self.monogram(for: fallbackTitle))
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(.white.opacity(0.9))
                .minimumScaleFactor(0.5)
                .padding(6)
        }
    }

    private func loadImage() async {
        guard let hash = artworkHash, !hash.isEmpty else {
            image = nil
            loadedHash = nil
            return
        }
        let cacheKey = "\(hash)_\(size.filenameSuffix)"
        if let cached = ArtworkMemoryCache.shared.image(for: cacheKey) {
            image = cached
            loadedHash = hash
            return
        }

        // Preserve existing artwork while reloading the same hash during pull-to-refresh.
        if loadedHash != hash {
            image = nil
        }

        let provider = urlProvider
        let suffix = size.filenameSuffix
        let loaded = await Task.detached(priority: .utility) { () -> UIImage? in
            let url: URL?
            if let provider {
                url = await provider()
            } else {
                let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                url = caches?
                    .appendingPathComponent("Artwork", isDirectory: true)
                    .appendingPathComponent("\(hash)_\(suffix).jpg", isDirectory: false)
            }
            guard let url, FileManager.default.fileExists(atPath: url.path),
                  let data = try? Data(contentsOf: url),
                  let decoded = UIImage(data: data) else {
                return nil
            }
            ArtworkMemoryCache.shared.setImage(decoded, for: cacheKey)
            return decoded
        }.value

        guard !Task.isCancelled else { return }
        if loaded != nil || loadedHash != hash {
            image = loaded
            loadedHash = loaded != nil ? hash : nil
        }
    }

    private static func monogram(for title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "♪" }
        let parts = trimmed.split(separator: " ")
        if parts.count >= 2 {
            let chars = parts.prefix(2).compactMap(\.first)
            return String(chars).uppercased()
        }
        return String(trimmed.prefix(2)).uppercased()
    }

    private static func placeholderColors(for title: String) -> (Color, Color) {
        let hash = abs(title.hashValue)
        let hues: [(Double, Double)] = [
            (0.58, 0.66),
            (0.95, 0.04),
            (0.76, 0.84),
            (0.42, 0.52),
            (0.08, 0.14),
            (0.62, 0.72)
        ]
        let pair = hues[hash % hues.count]
        return (
            Color(hue: pair.0, saturation: 0.42, brightness: 0.68),
            Color(hue: pair.1, saturation: 0.52, brightness: 0.44)
        )
    }
}

/// Visual display variants for `AlbumCard`.
public enum AlbumCardStyle: Sendable {
    /// Artwork only with optional bottom-left circular play button (4x2 & 3-col grids).
    case compact
    /// Artwork with bottom-left play button + title & artist below (horizontal carousels & album grid).
    case standard
    /// Horizontal row with square thumbnail, title, optional subtitle, and overflow menu (`最常播放的專輯`).
    case row
}

/// Shared Symfonium-style album card supporting compact grids, labeled carousels, and list rows.
public struct AlbumCard: View {
    public let album: Album
    public var style: AlbumCardStyle
    public var isFavorite: Bool
    public var showPlayButton: Bool
    public var cornerRadius: CGFloat
    public var rowTrailingPadding: CGFloat
    public var onTap: () -> Void
    public var onPlay: (() -> Void)?
    public var onMenu: (() -> Void)?

    public init(
        album: Album,
        style: AlbumCardStyle = .standard,
        isFavorite: Bool = false,
        showPlayButton: Bool = true,
        cornerRadius: CGFloat = OlienRadius.tile,
        rowTrailingPadding: CGFloat = 16,
        onTap: @escaping () -> Void,
        onPlay: (() -> Void)? = nil,
        onMenu: (() -> Void)? = nil
    ) {
        self.album = album
        self.style = style
        self.isFavorite = isFavorite
        self.showPlayButton = showPlayButton
        self.cornerRadius = cornerRadius
        self.rowTrailingPadding = rowTrailingPadding
        self.onTap = onTap
        self.onPlay = onPlay
        self.onMenu = onMenu
    }

    public init(
        summary: AlbumSummary,
        style: AlbumCardStyle = .standard,
        showPlayButton: Bool = true,
        cornerRadius: CGFloat = OlienRadius.tile,
        rowTrailingPadding: CGFloat = 16,
        onTap: @escaping () -> Void,
        onPlay: (() -> Void)? = nil,
        onMenu: (() -> Void)? = nil
    ) {
        self.init(
            album: Album(
                id: summary.id,
                title: summary.title,
                albumArtist: summary.albumArtist,
                artistID: summary.artistID,
                year: summary.year,
                genre: summary.genre,
                trackCount: summary.trackCount,
                totalDuration: summary.totalDuration,
                artworkHash: summary.effectiveArtworkHash,
                addedAt: summary.addedAt
            ),
            style: style,
            isFavorite: summary.hasFavoriteTrack,
            showPlayButton: showPlayButton,
            cornerRadius: cornerRadius,
            rowTrailingPadding: rowTrailingPadding,
            onTap: onTap,
            onPlay: onPlay,
            onMenu: onMenu
        )
    }

    public var body: some View {
        switch style {
        case .compact:
            artworkBlock(playSize: 28, badgePadding: 6)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onTapGesture(perform: onTap)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(album.title)
                .accessibilityAddTraits(.isButton)

        case .standard:
            VStack(alignment: .leading, spacing: 6) {
                artworkBlock(playSize: 34, badgePadding: 8)
                Text(album.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(album.albumArtist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(album.title), \(album.albumArtist)")
            .accessibilityAddTraits(.isButton)

        case .row:
            HStack(spacing: 12) {
                ArtworkImageView(
                    artworkHash: album.artworkHash,
                    fallbackTitle: album.title,
                    size: .grid300,
                    cornerRadius: OlienRadius.small
                )
                .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 2) {
                    Text(album.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !album.albumArtist.isEmpty {
                        Text(album.albumArtist)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let onMenu {
                    Button(action: onMenu) {
                        Image(systemName: "ellipsis")
                            .rotationEffect(.degrees(90))
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多選項")
                }
            }
            .padding(.leading, 16)
            .padding(.trailing, rowTrailingPadding)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
        }
    }

    private func artworkBlock(playSize: CGFloat, badgePadding: CGFloat) -> some View {
        ZStack {
            ArtworkImageView(
                artworkHash: album.artworkHash,
                fallbackTitle: album.title,
                size: .grid300,
                cornerRadius: cornerRadius
            )
            .aspectRatio(1, contentMode: .fit)

            if isFavorite {
                VStack {
                    HStack {
                        Spacer()
                        Image(systemName: "heart.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(OlienPalette.favoriteTint)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(OlienPalette.playBadgeBackground))
                            .padding(badgePadding)
                    }
                    Spacer()
                }
            }

            if showPlayButton {
                VStack {
                    Spacer()
                    HStack {
                        Button {
                            if let onPlay {
                                onPlay()
                            } else {
                                onTap()
                            }
                        } label: {
                            Image(systemName: "play.fill")
                                .font(.system(size: playSize * 0.42, weight: .bold))
                                .foregroundStyle(Color.primary.opacity(0.85))
                                .offset(x: 1)
                                .frame(width: playSize, height: playSize)
                                .background(Circle().fill(OlienPalette.playBadgeBackground))
                                .shadow(color: Color.black.opacity(0.14), radius: 3, x: 0, y: 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("播放 \(album.title)")
                        .padding(badgePadding)
                        Spacer()
                    }
                }
            }
        }
    }
}

/// Wide horizontal card used in Home's `繼續收聽` carousel.
public struct ContinueListeningCard: View {
    public let track: Track
    public let subtitlePrefix: String?
    public var onTap: () -> Void
    public var onPlay: () -> Void

    public init(
        track: Track,
        subtitlePrefix: String? = nil,
        onTap: @escaping () -> Void,
        onPlay: @escaping () -> Void
    ) {
        self.track = track
        self.subtitlePrefix = subtitlePrefix
        self.onTap = onTap
        self.onPlay = onPlay
    }

    public var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomLeading) {
                ArtworkImageView(
                    artworkHash: track.artworkHash,
                    fallbackTitle: track.albumTitle ?? track.title,
                    size: .grid300,
                    cornerRadius: OlienRadius.small
                )
                .frame(width: 72, height: 72)

                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.primary.opacity(0.88))
                        .offset(x: 1)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(OlienPalette.playBadgeBackground))
                }
                .buttonStyle(.plain)
                .padding(5)
                .accessibilityLabel("播放 \(track.title)")
            }

            VStack(alignment: .leading, spacing: 4) {
                if let subtitlePrefix, !subtitlePrefix.isEmpty {
                    Text("\(subtitlePrefix) · \(track.title)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } else {
                    Text(track.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Text(track.albumTitle ?? track.artistName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous)
                .fill(OlienPalette.surface)
        )
        .contentShape(RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous))
        .onTapGesture(perform: onTap)
    }
}

/// Shared track row matching Home's `最愛的歌曲` layout: thumbnail, title, right-aligned duration + heart + overflow.
public struct TrackListRow: View {
    public let track: Track
    public var showFavoriteHeart: Bool
    public var trailingPadding: CGFloat
    public var onTap: () -> Void
    public var onToggleFavorite: (() -> Void)?
    public var onMenu: (() -> Void)?

    public init(
        track: Track,
        showFavoriteHeart: Bool = true,
        trailingPadding: CGFloat = 16,
        onTap: @escaping () -> Void,
        onToggleFavorite: (() -> Void)? = nil,
        onMenu: (() -> Void)? = nil
    ) {
        self.track = track
        self.showFavoriteHeart = showFavoriteHeart
        self.trailingPadding = trailingPadding
        self.onTap = onTap
        self.onToggleFavorite = onToggleFavorite
        self.onMenu = onMenu
    }

    public var body: some View {
        HStack(spacing: 12) {
            ArtworkImageView(
                artworkHash: track.artworkHash,
                fallbackTitle: track.albumTitle ?? track.title,
                size: .grid300,
                cornerRadius: OlienRadius.small
            )
            .frame(width: 52, height: 52)

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 4) {
                Text(Self.formatDuration(track.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                if showFavoriteHeart && track.isFavorite {
                    Button {
                        onToggleFavorite?()
                    } label: {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(OlienPalette.favoriteTint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消最愛")
                }
            }

            if let onMenu {
                Button(action: onMenu) {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("更多選項")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, trailingPadding)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

import Foundation
import Observation
import SwiftUI
import UIKit

/// Observable theme engine driving Spotify-style dark cocoon surfaces (`#121212` / `#181818`),
/// optional adaptive Now Playing artwork gradients, Mini-Player tints, and WCAG AA-compliant
/// foreground contrast with `0.45s` easeInOut cross-fades for Olein Player.
@MainActor
@Observable
public final class SymfoniumThemeEngine {
    public static let transitionDuration: TimeInterval = 0.45

    private static let nearBlackCanvas = Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 18.0 / 255.0)
    private static let darkSurfaceRGB = RGBColor(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 24.0 / 255.0)
    private static let spotifyGreenRGB = RGBColor(red: 30.0 / 255.0, green: 215.0 / 255.0, blue: 96.0 / 255.0)

    public private(set) var palette: ExtractedArtworkPalette = .default
    public private(set) var currentArtworkKey: String?

    private var extractionTask: Task<Void, Never>?

    public init() {}

    // MARK: - Convenience Theme Colors

    public var primaryColor: Color {
        palette.primary.swiftUIColor
    }

    public var secondaryColor: Color {
        palette.secondary.swiftUIColor
    }

    public var surfaceAccentColor: Color {
        palette.surfaceAccent.swiftUIColor
    }

    /// Canonical Spotify Green (`#1ED760`) brand accent matching `DESIGN.md`.
    public var brandAccentColor: Color {
        Self.spotifyGreenRGB.swiftUIColor
    }

    public var foregroundPrimary: Color {
        palette.foregroundPrimary.swiftUIColor
    }

    public var foregroundSecondary: Color {
        palette.foregroundSecondary.swiftUIColor
    }

    /// Dynamic artwork-tinted gradient blending cleanly into Spotify near-black (`#121212`).
    public var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [
                palette.primary.swiftUIColor,
                palette.secondary.swiftUIColor,
                Self.nearBlackCanvas
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var pillBackgroundColor: Color {
        palette.surfaceAccent.swiftUIColor.opacity(0.20)
    }

    /// Adaptive artwork-derived background tint for the floating Mini-Player pill.
    /// Dark mode stays anchored to `#181818` surface with subtle artwork warmth; light mode uses soft tint.
    public var miniPlayerTintColor: Color {
        let darkRGB = palette.surfaceAccent.blended(with: Self.darkSurfaceRGB, amount: 0.78)
        let lightRGB = palette.surfaceAccent.blended(with: .white, amount: 0.72)
        return Color(
            uiColor: UIColor { traits in
                let target = traits.userInterfaceStyle == .dark ? darkRGB : lightRGB
                return UIColor(red: target.red, green: target.green, blue: target.blue, alpha: 1.0)
            }
        )
    }

    /// Readable accent color for mini-player progress bar and active glyphs.
    public var miniPlayerAccentColor: Color {
        let darkRGB = palette.surfaceAccent.adjusted(
            saturationMultiplier: 1.15,
            brightnessMultiplier: 1.1,
            minBrightness: 0.55,
            maxBrightness: 0.90
        )
        let lightRGB = palette.surfaceAccent.adjusted(
            saturationMultiplier: 1.1,
            brightnessMultiplier: 0.72,
            minBrightness: 0.28,
            maxBrightness: 0.65
        )
        return Color(
            uiColor: UIColor { traits in
                let target = traits.userInterfaceStyle == .dark ? darkRGB : lightRGB
                return UIColor(red: target.red, green: target.green, blue: target.blue, alpha: 1.0)
            }
        )
    }

    /// Artwork-derived gradient for full-screen Now Playing resolving into `#121212`.
    public var warmBackgroundGradient: LinearGradient {
        LinearGradient(
            colors: [
                palette.primary.blended(with: palette.surfaceAccent, amount: 0.30).swiftUIColor,
                palette.secondary.swiftUIColor,
                Self.nearBlackCanvas
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: - Adaptive Updates (Off-Main-Thread Extraction)

    /// Updates the active theme from an artwork file URL, extracting colors off the main thread.
    public func updateTheme(fromArtworkURL url: URL?, cacheKey: String?) {
        if let cacheKey, cacheKey == currentArtworkKey {
            return
        }
        extractionTask?.cancel()
        currentArtworkKey = cacheKey

        guard let url else {
            applyPalette(.default)
            return
        }

        extractionTask = Task { [weak self] in
            let extracted = await ArtworkColorExtractor.extractPalette(from: url)
            guard !Task.isCancelled else { return }
            self?.applyPalette(extracted)
        }
    }

    /// Updates the active theme from raw image `Data`, extracting colors off the main thread.
    public func updateTheme(fromImageData data: Data?, cacheKey: String?) {
        if let cacheKey, cacheKey == currentArtworkKey {
            return
        }
        extractionTask?.cancel()
        currentArtworkKey = cacheKey

        guard let data else {
            applyPalette(.default)
            return
        }

        extractionTask = Task { [weak self] in
            let extracted = await ArtworkColorExtractor.extractPalette(from: data)
            guard !Task.isCancelled else { return }
            self?.applyPalette(extracted)
        }
    }

    /// Updates the active theme from a `UIImage`, extracting colors off the main thread.
    public func updateTheme(from image: UIImage?, cacheKey: String?) {
        if let cacheKey, cacheKey == currentArtworkKey {
            return
        }
        extractionTask?.cancel()
        currentArtworkKey = cacheKey

        guard let image else {
            applyPalette(.default)
            return
        }

        extractionTask = Task { [weak self] in
            let extracted = await ArtworkColorExtractor.extractPalette(from: image)
            guard !Task.isCancelled else { return }
            self?.applyPalette(extracted)
        }
    }

    /// Resets the theme to the default dark palette with a smooth transition.
    public func resetToDefault() {
        extractionTask?.cancel()
        currentArtworkKey = nil
        applyPalette(.default)
    }

    private func applyPalette(_ newPalette: ExtractedArtworkPalette) {
        withAnimation(.easeInOut(duration: Self.transitionDuration)) {
            palette = newPalette
        }
    }
}

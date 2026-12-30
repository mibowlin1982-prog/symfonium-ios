import Foundation
import Observation
import SwiftUI
import UIKit

/// Observable theme engine driving adaptive Now Playing gradients, Mini-Player tints,
/// and WCAG AA-compliant foreground contrast with `0.45s` easeInOut cross-fades.
@MainActor
@Observable
public final class SymfoniumThemeEngine {
    public static let transitionDuration: TimeInterval = 0.45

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

    public var foregroundPrimary: Color {
        palette.foregroundPrimary.swiftUIColor
    }

    public var foregroundSecondary: Color {
        palette.foregroundSecondary.swiftUIColor
    }

    public var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [
                palette.primary.swiftUIColor,
                palette.secondary.swiftUIColor,
                Color.black.opacity(0.92)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    public var pillBackgroundColor: Color {
        palette.surfaceAccent.swiftUIColor.opacity(0.20)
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

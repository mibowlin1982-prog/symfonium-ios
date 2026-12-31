import CoreGraphics
import Foundation
import SwiftUI
import UIKit

/// Soft, warm, artwork-derived light palette modeled after the Symfonium Now Playing
/// and floating Mini-Player surfaces, with guaranteed readable ink contrast.
public struct PlayerWarmPalette: Sendable, Equatable {
    public let backgroundTop: RGBColor
    public let backgroundBottom: RGBColor
    public let surfacePill: RGBColor
    public let surfacePillStrong: RGBColor
    public let accent: RGBColor
    public let accentMuted: RGBColor
    public let accentBuffered: RGBColor
    public let inkPrimary: RGBColor
    public let inkSecondary: RGBColor
    public let inkOnAccent: RGBColor
    public let miniPlayerBackground: RGBColor
    public let miniPlayerAccent: RGBColor

    public init(
        backgroundTop: RGBColor,
        backgroundBottom: RGBColor,
        surfacePill: RGBColor,
        surfacePillStrong: RGBColor,
        accent: RGBColor,
        accentMuted: RGBColor,
        accentBuffered: RGBColor,
        inkPrimary: RGBColor,
        inkSecondary: RGBColor,
        inkOnAccent: RGBColor,
        miniPlayerBackground: RGBColor,
        miniPlayerAccent: RGBColor
    ) {
        self.backgroundTop = backgroundTop
        self.backgroundBottom = backgroundBottom
        self.surfacePill = surfacePill
        self.surfacePillStrong = surfacePillStrong
        self.accent = accent
        self.accentMuted = accentMuted
        self.accentBuffered = accentBuffered
        self.inkPrimary = inkPrimary
        self.inkSecondary = inkSecondary
        self.inkOnAccent = inkOnAccent
        self.miniPlayerBackground = miniPlayerBackground
        self.miniPlayerAccent = miniPlayerAccent
    }

    /// Warm cream/golden default matching the soft Symfonium light aesthetic.
    public static let `default` = PlayerWarmPalette.fromBaseColor(
        RGBColor(red: 0.62, green: 0.50, blue: 0.22),
        miniTint: RGBColor(red: 0.78, green: 0.42, blue: 0.46)
    )

    public var backgroundGradient: LinearGradient {
        LinearGradient(
            colors: [
                backgroundTop.swiftUIColor,
                backgroundBottom.swiftUIColor
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    /// Builds a warm light pastel palette from a single base accent color.
    public static func fromBaseColor(
        _ base: RGBColor,
        miniTint: RGBColor? = nil
    ) -> PlayerWarmPalette {
        let cream = RGBColor(red: 0.985, green: 0.975, blue: 0.950)
        let softWhite = RGBColor(red: 0.995, green: 0.990, blue: 0.980)

        let bgTop = base.adjusted(
            saturationMultiplier: 0.45,
            brightnessMultiplier: 1.35,
            minBrightness: 0.90,
            maxBrightness: 0.96
        ).blended(with: cream, amount: 0.55)

        let bgBottom = base.adjusted(
            saturationMultiplier: 0.36,
            brightnessMultiplier: 1.40,
            minBrightness: 0.93,
            maxBrightness: 0.98
        ).blended(with: softWhite, amount: 0.68)

        let pill = bgTop.blended(with: .white, amount: 0.55)
        let pillStrong = base.adjusted(
            saturationMultiplier: 0.35,
            brightnessMultiplier: 1.15,
            minBrightness: 0.78,
            maxBrightness: 0.88
        ).blended(with: bgTop, amount: 0.45)

        let accent = base.adjusted(
            saturationMultiplier: 1.12,
            brightnessMultiplier: 0.82,
            minBrightness: 0.36,
            maxBrightness: 0.56
        )

        let accentMuted = bgTop.blended(with: accent, amount: 0.22)
        let accentBuffered = bgTop.blended(with: accent, amount: 0.40)

        let inkPrimary = RGBColor(red: 0.11, green: 0.10, blue: 0.09)
        let inkSecondary = inkPrimary.blended(with: bgBottom, amount: 0.38)
        let inkOnAccent: RGBColor = accent.relativeLuminance > 0.38 ? inkPrimary : .white

        let miniBase = miniTint ?? base
        let miniBg = miniBase.adjusted(
            saturationMultiplier: 0.42,
            brightnessMultiplier: 1.28,
            minBrightness: 0.87,
            maxBrightness: 0.93
        ).blended(with: RGBColor(red: 0.96, green: 0.90, blue: 0.91), amount: 0.42)

        let miniAccent = miniBase.adjusted(
            saturationMultiplier: 1.15,
            brightnessMultiplier: 0.78,
            minBrightness: 0.38,
            maxBrightness: 0.58
        )

        return PlayerWarmPalette(
            backgroundTop: bgTop,
            backgroundBottom: bgBottom,
            surfacePill: pill,
            surfacePillStrong: pillStrong,
            accent: accent,
            accentMuted: accentMuted,
            accentBuffered: accentBuffered,
            inkPrimary: inkPrimary,
            inkSecondary: inkSecondary,
            inkOnAccent: inkOnAccent,
            miniPlayerBackground: miniBg,
            miniPlayerAccent: miniAccent
        )
    }

    /// Extracts a warm light palette off the main thread from a `UIImage`.
    public static func extract(from image: UIImage?) async -> PlayerWarmPalette {
        guard let cgImage = image?.cgImage else { return .default }
        return await Task.detached(priority: .userInitiated) {
            extractSync(from: cgImage)
        }.value
    }

    /// Extracts a warm light palette directly from raw image data off the main thread.
    public static func extract(fromData data: Data?) async -> PlayerWarmPalette {
        guard let data else { return .default }
        return await Task.detached(priority: .userInitiated) {
            guard let uiImage = UIImage(data: data),
                  let cgImage = uiImage.cgImage else {
                return .default
            }
            return extractSync(from: cgImage)
        }.value
    }

    /// Fallback palette derived from `SymfoniumThemeEngine`'s extracted palette.
    @MainActor
    public static func fromThemeEngine(_ themeEngine: SymfoniumThemeEngine) -> PlayerWarmPalette {
        fromBaseColor(themeEngine.palette.surfaceAccent)
    }

    nonisolated private static func extractSync(from cgImage: CGImage) -> PlayerWarmPalette {
        let size = 24
        let bytesPerPixel = 4
        let bytesPerRow = size * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: size * size * bytesPerPixel)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &pixels,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return .default
        }

        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var totalWeight = 0.0

        var bestScore = -1.0
        var bestVibrant = RGBColor(red: 0.62, green: 0.50, blue: 0.22)

        for idx in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let r = Double(pixels[idx]) / 255.0
            let g = Double(pixels[idx + 1]) / 255.0
            let b = Double(pixels[idx + 2]) / 255.0
            let a = Double(pixels[idx + 3]) / 255.0
            guard a > 0.5 else { continue }

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let saturation = maxC > 0 ? (maxC - minC) / maxC : 0
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b

            // Exclude near-black / near-white pixels from dominant hue average.
            let weight = (luminance > 0.12 && luminance < 0.90) ? (0.35 + saturation * 1.4) : 0.08
            sumR += r * weight
            sumG += g * weight
            sumB += b * weight
            totalWeight += weight

            let brightWeight = (maxC > 0.22 && maxC < 0.92 && saturation > 0.18) ? 1.0 : 0.25
            let score = saturation * brightWeight
            if score > bestScore {
                bestScore = score
                bestVibrant = RGBColor(red: r, green: g, blue: b)
            }
        }

        let avgColor: RGBColor
        if totalWeight > 0 {
            avgColor = RGBColor(red: sumR / totalWeight, green: sumG / totalWeight, blue: sumB / totalWeight)
        } else {
            avgColor = bestVibrant
        }

        // Blend overall warmth with vibrant accent for an authentic Symfonium gradient feel.
        let blendedBase = avgColor.blended(with: bestVibrant, amount: 0.42)
        let miniTint = bestVibrant.blended(with: RGBColor(red: 0.80, green: 0.48, blue: 0.52), amount: 0.28)
        return fromBaseColor(blendedBase, miniTint: miniTint)
    }
}

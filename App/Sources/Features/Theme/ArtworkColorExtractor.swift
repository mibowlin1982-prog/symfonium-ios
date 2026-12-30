import CoreGraphics
import CoreImage
import Foundation
import SwiftUI
import UIKit

/// Lightweight, `Sendable` RGB color representation in sRGB `[0, 1]` space.
public struct RGBColor: Sendable, Equatable, Hashable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
    }

    public var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue)
    }

    /// Relative luminance per WCAG 2.1 (`0.0` black to `1.0` white).
    public var relativeLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.03928
                ? channel / 12.92
                : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red)
            + 0.7152 * linearize(green)
            + 0.0722 * linearize(blue)
    }

    /// WCAG 2.1 contrast ratio against `other` (`1.0` to `21.0`).
    public func contrastRatio(with other: RGBColor) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// Returns `true` if the contrast ratio with `background` meets WCAG AA (`>= 4.5:1`).
    public func meetsWCAGAA(on background: RGBColor) -> Bool {
        contrastRatio(with: background) >= 4.5
    }

    /// Adjusts saturation and brightness in HSB space for vibrant dark-mode backdrops.
    public func adjusted(
        saturationMultiplier: Double = 1.0,
        brightnessMultiplier: Double = 1.0,
        minBrightness: Double = 0.0,
        maxBrightness: Double = 1.0
    ) -> RGBColor {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        let uiColor = UIColor(red: red, green: green, blue: blue, alpha: 1.0)
        uiColor.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        let newS = min(max(Double(s) * saturationMultiplier, 0), 1)
        let newB = min(max(Double(b) * brightnessMultiplier, minBrightness), maxBrightness)
        let adjusted = UIColor(hue: h, saturation: newS, brightness: newB, alpha: 1.0)

        var r: CGFloat = 0
        var g: CGFloat = 0
        var bl: CGFloat = 0
        adjusted.getRed(&r, green: &g, blue: &bl, alpha: &a)
        return RGBColor(red: Double(r), green: Double(g), blue: Double(bl))
    }

    /// Blends `self` toward `target` by `amount` in `[0, 1]`.
    public func blended(with target: RGBColor, amount: Double) -> RGBColor {
        let t = min(max(amount, 0), 1)
        return RGBColor(
            red: red + (target.red - red) * t,
            green: green + (target.green - green) * t,
            blue: blue + (target.blue - blue) * t
        )
    }

    public static let black = RGBColor(red: 0, green: 0, blue: 0)
    public static let white = RGBColor(red: 1, green: 1, blue: 1)
    public static let defaultPrimary = RGBColor(red: 0.12, green: 0.16, blue: 0.26)
    public static let defaultSecondary = RGBColor(red: 0.08, green: 0.09, blue: 0.14)
    public static let defaultSurfaceAccent = RGBColor(red: 0.35, green: 0.56, blue: 0.96)
}

/// Extracted adaptive color palette from album artwork, with WCAG AA-compliant foreground colors.
public struct ExtractedArtworkPalette: Sendable, Equatable {
    public let primary: RGBColor
    public let secondary: RGBColor
    public let surfaceAccent: RGBColor
    public let foregroundPrimary: RGBColor
    public let foregroundSecondary: RGBColor

    public init(
        primary: RGBColor,
        secondary: RGBColor,
        surfaceAccent: RGBColor,
        foregroundPrimary: RGBColor,
        foregroundSecondary: RGBColor
    ) {
        self.primary = primary
        self.secondary = secondary
        self.surfaceAccent = surfaceAccent
        self.foregroundPrimary = foregroundPrimary
        self.foregroundSecondary = foregroundSecondary
    }

    public static let `default` = ArtworkColorExtractor.buildPalette(
        primaryRaw: .defaultPrimary,
        secondaryRaw: .defaultSecondary,
        accentRaw: .defaultSurfaceAccent
    )
}

/// Off-main-thread album artwork color extractor using Core Image (`CIAreaAverage`)
/// and downsampled pixel-quadrant vibrancy analysis.
public enum ArtworkColorExtractor {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Extracts primary, secondary, and surface accent colors from `imageData` off the main thread.
    public static func extractPalette(from imageData: Data) async -> ExtractedArtworkPalette {
        await Task.detached(priority: .userInitiated) {
            guard let uiImage = UIImage(data: imageData) else {
                return .default
            }
            return extractPaletteSync(from: uiImage)
        }.value
    }

    /// Extracts primary, secondary, and surface accent colors from `imageURL` off the main thread.
    public static func extractPalette(from imageURL: URL) async -> ExtractedArtworkPalette {
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: imageURL),
                  let uiImage = UIImage(data: data) else {
                return .default
            }
            return extractPaletteSync(from: uiImage)
        }.value
    }

    /// Extracts primary, secondary, and surface accent colors from a `UIImage` off the main thread.
    public static func extractPalette(from image: UIImage) async -> ExtractedArtworkPalette {
        // Capture CGImage before hopping off the caller's executor.
        guard let cgImage = image.cgImage else {
            return .default
        }
        return await Task.detached(priority: .userInitiated) {
            extractPaletteSync(from: cgImage)
        }.value
    }

    /// Synchronous extraction helper intended for background threads only.
    nonisolated public static func extractPaletteSync(from image: UIImage) -> ExtractedArtworkPalette {
        guard let cgImage = image.cgImage else {
            return .default
        }
        return extractPaletteSync(from: cgImage)
    }

    /// Synchronous extraction helper intended for background threads only.
    nonisolated public static func extractPaletteSync(from cgImage: CGImage) -> ExtractedArtworkPalette {
        let ciImage = CIImage(cgImage: cgImage)
        let extent = ciImage.extent
        guard !extent.isEmpty else { return .default }

        // 1. Overall average via CIAreaAverage for primary backdrop tone.
        let overallAverage = areaAverageColor(in: ciImage, rect: extent) ?? .defaultPrimary

        // 2. Top-half vs bottom-half average for secondary gradient depth.
        let bottomHalf = CGRect(
            x: extent.minX,
            y: extent.minY,
            width: extent.width,
            height: extent.height * 0.5
        )
        let secondaryAverage = areaAverageColor(in: ciImage, rect: bottomHalf) ?? overallAverage

        // 3. Downsample to 24x24 to find the most vibrant non-gray accent color.
        let vibrantAccent = findVibrantAccentColor(in: cgImage) ?? overallAverage

        return buildPalette(
            primaryRaw: overallAverage,
            secondaryRaw: secondaryAverage,
            accentRaw: vibrantAccent
        )
    }

    /// Builds a dark-mode-safe, WCAG AA (`>= 4.5:1`) palette from raw extracted colors.
    nonisolated public static func buildPalette(
        primaryRaw: RGBColor,
        secondaryRaw: RGBColor,
        accentRaw: RGBColor
    ) -> ExtractedArtworkPalette {
        // Keep backdrop rich but dark enough so light foreground text always achieves >= 4.5:1 contrast.
        let primary = primaryRaw.adjusted(
            saturationMultiplier: 1.15,
            brightnessMultiplier: 0.42,
            minBrightness: 0.08,
            maxBrightness: 0.28
        )
        let secondary = secondaryRaw.adjusted(
            saturationMultiplier: 1.05,
            brightnessMultiplier: 0.28,
            minBrightness: 0.05,
            maxBrightness: 0.18
        )
        let surfaceAccent = accentRaw.adjusted(
            saturationMultiplier: 1.25,
            brightnessMultiplier: 1.1,
            minBrightness: 0.45,
            maxBrightness: 0.90
        )

        let foregroundPrimary = ensureWCAGAAForeground(
            preferred: .white,
            against: primary,
            secondaryBackground: secondary
        )
        let mutedWhite = RGBColor(red: 0.84, green: 0.86, blue: 0.90)
        let foregroundSecondary = ensureWCAGAAForeground(
            preferred: mutedWhite,
            against: primary,
            secondaryBackground: secondary
        )

        return ExtractedArtworkPalette(
            primary: primary,
            secondary: secondary,
            surfaceAccent: surfaceAccent,
            foregroundPrimary: foregroundPrimary,
            foregroundSecondary: foregroundSecondary
        )
    }

    /// Guarantees `>= 4.5:1` WCAG AA contrast against both gradient stops.
    nonisolated public static func ensureWCAGAAForeground(
        preferred: RGBColor,
        against primaryBackground: RGBColor,
        secondaryBackground: RGBColor
    ) -> RGBColor {
        let minRatio = min(
            preferred.contrastRatio(with: primaryBackground),
            preferred.contrastRatio(with: secondaryBackground)
        )
        if minRatio >= 4.5 {
            return preferred
        }

        // Progressively blend toward pure white or pure black, whichever yields higher contrast.
        let whiteMin = min(
            RGBColor.white.contrastRatio(with: primaryBackground),
            RGBColor.white.contrastRatio(with: secondaryBackground)
        )
        let blackMin = min(
            RGBColor.black.contrastRatio(with: primaryBackground),
            RGBColor.black.contrastRatio(with: secondaryBackground)
        )
        let target: RGBColor = whiteMin >= blackMin ? .white : .black

        for step in stride(from: 0.1, through: 1.0, by: 0.1) {
            let candidate = preferred.blended(with: target, amount: step)
            let ratio = min(
                candidate.contrastRatio(with: primaryBackground),
                candidate.contrastRatio(with: secondaryBackground)
            )
            if ratio >= 4.5 {
                return candidate
            }
        }
        return target
    }

    // MARK: - Core Image & Downsampled Pixel Sampling

    nonisolated private static func areaAverageColor(in image: CIImage, rect: CGRect) -> RGBColor? {
        guard let filter = CIFilter(name: "CIAreaAverage") else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(CIVector(cgRect: rect), forKey: kCIInputExtentKey)
        guard let output = filter.outputImage else { return nil }

        var bitmap = [UInt8](repeating: 0, count: 4)
        ciContext.render(
            output,
            toBitmap: &bitmap,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return RGBColor(
            red: Double(bitmap[0]) / 255.0,
            green: Double(bitmap[1]) / 255.0,
            blue: Double(bitmap[2]) / 255.0
        )
    }

    nonisolated private static func findVibrantAccentColor(in cgImage: CGImage) -> RGBColor? {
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
            return nil
        }

        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var bestScore = -1.0
        var bestColor: RGBColor?

        for idx in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let r = Double(pixels[idx]) / 255.0
            let g = Double(pixels[idx + 1]) / 255.0
            let b = Double(pixels[idx + 2]) / 255.0
            let a = Double(pixels[idx + 3]) / 255.0
            guard a > 0.5 else { continue }

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let saturation = maxC > 0 ? (maxC - minC) / maxC : 0
            let brightness = maxC

            // Prefer saturated, mid-to-bright colors; penalize near-black and near-white.
            let brightnessWeight = (brightness > 0.15 && brightness < 0.95) ? 1.0 : 0.25
            let score = saturation * brightnessWeight
            if score > bestScore {
                bestScore = score
                bestColor = RGBColor(red: r, green: g, blue: b)
            }
        }

        return bestColor
    }
}

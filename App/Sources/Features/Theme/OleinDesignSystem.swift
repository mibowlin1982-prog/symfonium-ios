import SwiftUI
import UIKit

/// Spotify-inspired dark-first adaptive color tokens for Olein Player.
/// Dark mode (primary) uses the near-black cocoon (`#121212` / `#181818` / `#1f1f1f`)
/// with `#1ed760` as the singular functional brand accent (matching `DESIGN.md`).
public enum OleinPalette {
    // MARK: - Core Surfaces

    /// Main screen canvas background (`#121212` dark / `#F6F6F6` light).
    public static let background = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 18.0 / 255.0, alpha: 1.0)
                : UIColor(red: 246.0 / 255.0, green: 246.0 / 255.0, blue: 246.0 / 255.0, alpha: 1.0)
        }
    )

    /// Standard card / grouped container surface (`#181818` dark / `#EFEFEF` light).
    public static let surface = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 24.0 / 255.0, alpha: 1.0)
                : UIColor(red: 239.0 / 255.0, green: 239.0 / 255.0, blue: 239.0 / 255.0, alpha: 1.0)
        }
    )

    /// Subtle pill bar container (`TopActionBar` capsule, `#1F1F1F` dark / `#E8E8E8` light).
    public static let pillContainer = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 31.0 / 255.0, green: 31.0 / 255.0, blue: 31.0 / 255.0, alpha: 0.96)
                : UIColor(red: 232.0 / 255.0, green: 232.0 / 255.0, blue: 232.0 / 255.0, alpha: 0.96)
        }
    )

    /// Elevated card surface for carousels and empty-state hero card (`#252525` dark / `#FFFFFF` light).
    public static let surfaceElevated = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 37.0 / 255.0, green: 37.0 / 255.0, blue: 37.0 / 255.0, alpha: 1.0)
                : UIColor(red: 1.000, green: 1.000, blue: 1.000, alpha: 1.0)
        }
    )

    /// Alternate elevated card surface (`#272727` dark / `#E8E8E8` light).
    public static let surfaceCardAlt = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 39.0 / 255.0, green: 39.0 / 255.0, blue: 39.0 / 255.0, alpha: 1.0)
                : UIColor(red: 232.0 / 255.0, green: 232.0 / 255.0, blue: 232.0 / 255.0, alpha: 1.0)
        }
    )

    // MARK: - Functional Actions & Brand Accent

    /// Primary Spotify Green fill for quick-action buttons, play CTAs, and active chips (`#1ED760` dark / `#1DB954` light).
    public static let quickActionFill = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 30.0 / 255.0, green: 215.0 / 255.0, blue: 96.0 / 255.0, alpha: 1.0)
                : UIColor(red: 29.0 / 255.0, green: 185.0 / 255.0, blue: 84.0 / 255.0, alpha: 1.0)
        }
    )

    /// High-contrast ink on top of `quickActionFill` (`#000000`, WCAG AAA >= 8.1:1 on both modes).
    public static let quickActionForeground = Color.black

    /// Brand primary green accent (`#1ED760` dark / accessible `#117A37` on light surfaces).
    public static let primaryAccent = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 30.0 / 255.0, green: 215.0 / 255.0, blue: 96.0 / 255.0, alpha: 1.0)
                : UIColor(red: 17.0 / 255.0, green: 122.0 / 255.0, blue: 55.0 / 255.0, alpha: 1.0)
        }
    )

    /// Canonical Spotify Green constant (`#1ED760`).
    public static let brandGreen = Color(red: 30.0 / 255.0, green: 215.0 / 255.0, blue: 96.0 / 255.0)

    /// Spotify Green border/solid variant (`#1DB954`).
    public static let brandGreenBorder = Color(red: 29.0 / 255.0, green: 185.0 / 255.0, blue: 84.0 / 255.0)

    /// Heart / favorite badge tint (`#1ED760` dark / `#117A37` light).
    public static let favoriteTint = primaryAccent

    // MARK: - Navigation & Chrome

    /// Bottom tab bar backdrop (`#121212` dark / `#FAFAFA` light).
    public static let tabBarBackground = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 18.0 / 255.0, alpha: 0.96)
                : UIColor(red: 250.0 / 255.0, green: 250.0 / 255.0, blue: 250.0 / 255.0, alpha: 0.98)
        }
    )

    /// Selected tab icon pill highlight (`#272727` dark / `#E3F5EA` light).
    public static let tabSelectedPill = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 39.0 / 255.0, green: 39.0 / 255.0, blue: 39.0 / 255.0, alpha: 1.0)
                : UIColor(red: 227.0 / 255.0, green: 245.0 / 255.0, blue: 234.0 / 255.0, alpha: 1.0)
        }
    )

    /// Selected tab icon foreground (`#1ED760` dark / `#0D692F` light).
    public static let tabSelectedForeground = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 30.0 / 255.0, green: 215.0 / 255.0, blue: 96.0 / 255.0, alpha: 1.0)
                : UIColor(red: 13.0 / 255.0, green: 105.0 / 255.0, blue: 47.0 / 255.0, alpha: 1.0)
        }
    )

    /// Circular play overlay background on album artwork (`#1F1F1F` dark / `#FFFFFF` light).
    public static let playBadgeBackground = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 31.0 / 255.0, green: 31.0 / 255.0, blue: 31.0 / 255.0, alpha: 0.90)
                : UIColor(red: 1.000, green: 1.000, blue: 1.000, alpha: 0.92)
        }
    )

    /// Default mini-player fallback tint when no artwork is extracted (`#252525` dark / `#EFEFEF` light).
    public static let miniPlayerFallbackTint = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 37.0 / 255.0, green: 37.0 / 255.0, blue: 37.0 / 255.0, alpha: 1.0)
                : UIColor(red: 239.0 / 255.0, green: 239.0 / 255.0, blue: 239.0 / 255.0, alpha: 1.0)
        }
    )

    // MARK: - Typography & Borders

    /// Primary text (`#FFFFFF` dark / `#121212` light).
    public static let textPrimary = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white
                : UIColor(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 18.0 / 255.0, alpha: 1.0)
        }
    )

    /// Bright secondary text (`#CBCBCB` dark / `#404040` light).
    public static let textSubtle = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 203.0 / 255.0, green: 203.0 / 255.0, blue: 203.0 / 255.0, alpha: 1.0)
                : UIColor(red: 64.0 / 255.0, green: 64.0 / 255.0, blue: 64.0 / 255.0, alpha: 1.0)
        }
    )

    /// Muted silver secondary text (`#B3B3B3` dark / `#595959` light).
    public static let textSecondary = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 179.0 / 255.0, green: 179.0 / 255.0, blue: 179.0 / 255.0, alpha: 1.0)
                : UIColor(red: 89.0 / 255.0, green: 89.0 / 255.0, blue: 89.0 / 255.0, alpha: 1.0)
        }
    )

    /// Subtle control border (`#4D4D4D` dark / `#CCCCCC` light).
    public static let borderSubtle = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 77.0 / 255.0, green: 77.0 / 255.0, blue: 77.0 / 255.0, alpha: 1.0)
                : UIColor(red: 204.0 / 255.0, green: 204.0 / 255.0, blue: 204.0 / 255.0, alpha: 1.0)
        }
    )

    /// Outlined button / search focus border (`#7C7C7C` dark / `#8C8C8C` light).
    public static let borderOutlined = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 124.0 / 255.0, green: 124.0 / 255.0, blue: 124.0 / 255.0, alpha: 1.0)
                : UIColor(red: 140.0 / 255.0, green: 140.0 / 255.0, blue: 140.0 / 255.0, alpha: 1.0)
        }
    )

    // MARK: - Semantic & Brand Icon Tokens

    /// Semantic negative red / Settings gear accent (`#F3727F` dark / `#D94B43` light).
    public static let settingsAccent = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 243.0 / 255.0, green: 114.0 / 255.0, blue: 127.0 / 255.0, alpha: 1.0)
                : UIColor(red: 217.0 / 255.0, green: 75.0 / 255.0, blue: 67.0 / 255.0, alpha: 1.0)
        }
    )

    /// Semantic error / destructive red (`#F3727F`).
    public static let semanticNegative = Color(red: 243.0 / 255.0, green: 114.0 / 255.0, blue: 127.0 / 255.0)

    /// Semantic warning orange (`#FFA42B`).
    public static let semanticWarning = Color(red: 255.0 / 255.0, green: 164.0 / 255.0, blue: 43.0 / 255.0)

    /// Semantic announcement / info blue (`#539DF5`).
    public static let semanticAnnouncement = Color(red: 83.0 / 255.0, green: 157.0 / 255.0, blue: 245.0 / 255.0)

    /// Minimalist off-white cream canvas matching the Olein Player panda AppIcon (`#F6F2E9`).
    public static let iconCreamBackground = Color(red: 246.0 / 255.0, green: 242.0 / 255.0, blue: 233.0 / 255.0)

    /// Heavy elevation shadow (`rgba(0,0,0,0.50)`) for dialogs, Mini-Player, and sheets.
    public static let heavyShadowColor = Color.black.opacity(0.50)

    /// Medium elevation shadow (`rgba(0,0,0,0.30)`) for elevated cards and menus.
    public static let mediumShadowColor = Color.black.opacity(0.30)
}

/// Shared corner-radius tokens for Olein Player (matching Spotify geometry in `DESIGN.md`).
public enum OleinRadius {
    public static let minimal: CGFloat = 2
    public static let subtle: CGFloat = 4
    public static let small: CGFloat = 6
    public static let tile: CGFloat = 8
    public static let card: CGFloat = 8
    public static let comfortable: CGFloat = 8
    public static let sheet: CGFloat = 20
    public static let largePill: CGFloat = 500
    public static let pill: CGFloat = 9999
    public static let circle: CGFloat = 9999
}

/// Minimalist Olein Player panda emblem.
/// Prefers bundled `LaunchLogo` (or legacy `OleinLogo`) asset; otherwise renders a clean
/// cream-background (`#F6F2E9`) minimalist panda head matching `DESIGN.md`.
public struct OleinPandaLogo: View {
    public var size: CGFloat

    public init(size: CGFloat = 44) {
        self.size = size
    }

    public var body: some View {
        if let image = UIImage(named: "LaunchLogo") ?? UIImage(named: "OleinLogo") {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        } else {
            Canvas { context, canvasSize in
                let w = canvasSize.width
                let h = canvasSize.height
                let cream = Color(red: 246.0 / 255.0, green: 242.0 / 255.0, blue: 233.0 / 255.0)
                let ink = Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 24.0 / 255.0)
                let greenAccent = Color(red: 30.0 / 255.0, green: 215.0 / 255.0, blue: 96.0 / 255.0)

                // Minimalist warm off-white cream square/badge background
                let bgRect = CGRect(x: 0, y: 0, width: w, height: h)
                context.fill(
                    Path(roundedRect: bgRect, cornerRadius: w * 0.22, style: .continuous),
                    with: .color(cream)
                )

                // Ears (balanced inside safe margins)
                let earSize = w * 0.22
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.16, y: h * 0.16, width: earSize, height: earSize)),
                    with: .color(ink)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.62, y: h * 0.16, width: earSize, height: earSize)),
                    with: .color(ink)
                )

                // Head
                let headRect = CGRect(x: w * 0.20, y: h * 0.25, width: w * 0.60, height: h * 0.56)
                context.fill(Path(ellipseIn: headRect), with: .color(cream))
                context.stroke(
                    Path(ellipseIn: headRect),
                    with: .color(ink),
                    lineWidth: max(1.2, w * 0.032)
                )

                // Minimalist headphone arc
                var arc = Path()
                arc.addArc(
                    center: CGPoint(x: w * 0.50, y: h * 0.49),
                    radius: w * 0.36,
                    startAngle: .degrees(196),
                    endAngle: .degrees(344),
                    clockwise: false
                )
                context.stroke(
                    arc,
                    with: .color(ink),
                    style: StrokeStyle(lineWidth: max(1.6, w * 0.048), lineCap: .round)
                )

                // Eye patches
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.29, y: h * 0.43, width: w * 0.15, height: h * 0.17)),
                    with: .color(ink)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.56, y: h * 0.43, width: w * 0.15, height: h * 0.17)),
                    with: .color(ink)
                )

                // Eye highlights
                let eyeDot = w * 0.052
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.34, y: h * 0.47, width: eyeDot, height: eyeDot)),
                    with: .color(cream)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.61, y: h * 0.47, width: eyeDot, height: eyeDot)),
                    with: .color(cream)
                )

                // Nose
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.46, y: h * 0.59, width: w * 0.08, height: h * 0.055)),
                    with: .color(ink)
                )

                // Subtle Spotify-green accent dot on headband
                let dot = w * 0.07
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.81 - dot * 0.5, y: h * 0.41 - dot * 0.5, width: dot, height: dot)),
                    with: .color(greenAccent)
                )
            }
            .frame(width: size, height: size)
            .shadow(color: OleinPalette.mediumShadowColor, radius: 4, x: 0, y: 2)
        }
    }
}

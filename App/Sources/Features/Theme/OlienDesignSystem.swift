import SwiftUI
import UIKit

/// Material-3 inspired adaptive color tokens for Olien Player.
/// Light mode matches the soft light-blue surfaces (`#F7F9FF` bg, `#E6EBF5` cards, sky-blue quick buttons).
public enum OlienPalette {
    /// Main screen canvas background (`#F7F9FF` light / `#0D1117` dark).
    public static let background = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.051, green: 0.067, blue: 0.090, alpha: 1.0)
                : UIColor(red: 0.969, green: 0.976, blue: 1.000, alpha: 1.0)
        }
    )

    /// Standard card / grouped container surface (`#E6EBF5` light / `#1A202C` dark).
    public static let surface = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.102, green: 0.125, blue: 0.173, alpha: 1.0)
                : UIColor(red: 0.902, green: 0.922, blue: 0.961, alpha: 1.0)
        }
    )

    /// Subtle pill bar container (`TopActionBar` capsule).
    public static let pillContainer = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.125, green: 0.153, blue: 0.212, alpha: 0.96)
                : UIColor(red: 0.918, green: 0.933, blue: 0.965, alpha: 0.96)
        }
    )

    /// Elevated card surface for carousels and empty-state hero card.
    public static let surfaceElevated = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.133, green: 0.165, blue: 0.227, alpha: 1.0)
                : UIColor(red: 1.000, green: 1.000, blue: 1.000, alpha: 1.0)
        }
    )

    /// Sky-blue fill for Home quick-action buttons (`歌曲混音`, `專輯混音`, etc.).
    public static let quickActionFill = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.133, green: 0.224, blue: 0.349, alpha: 1.0)
                : UIColor(red: 0.725, green: 0.839, blue: 0.980, alpha: 1.0)
        }
    )

    /// Text/icon tint on top of `quickActionFill`.
    public static let quickActionForeground = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.863, green: 0.922, blue: 1.000, alpha: 1.0)
                : UIColor(red: 0.055, green: 0.149, blue: 0.259, alpha: 1.0)
        }
    )

    /// Soft bottom tab bar backdrop (`#EEF2FA` light / `#121721` dark).
    public static let tabBarBackground = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.071, green: 0.090, blue: 0.129, alpha: 0.98)
                : UIColor(red: 0.933, green: 0.949, blue: 0.980, alpha: 0.98)
        }
    )

    /// Selected tab icon pill highlight (`#D6E3F8` light / `#233754` dark).
    public static let tabSelectedPill = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.137, green: 0.216, blue: 0.329, alpha: 1.0)
                : UIColor(red: 0.839, green: 0.890, blue: 0.973, alpha: 1.0)
        }
    )

    /// Selected tab icon foreground.
    public static let tabSelectedForeground = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.820, green: 0.902, blue: 1.000, alpha: 1.0)
                : UIColor(red: 0.118, green: 0.212, blue: 0.349, alpha: 1.0)
        }
    )

    /// Coral-red accent for Settings gear icon and important alerts (matches screenshot).
    public static let settingsAccent = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.961, green: 0.451, blue: 0.412, alpha: 1.0)
                : UIColor(red: 0.851, green: 0.294, blue: 0.263, alpha: 1.0)
        }
    )

    /// Brand primary blue accent.
    public static let primaryAccent = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.478, green: 0.682, blue: 1.000, alpha: 1.0)
                : UIColor(red: 0.180, green: 0.373, blue: 0.659, alpha: 1.0)
        }
    )

    /// Heart / favorite badge tint.
    public static let favoriteTint = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.569, green: 0.745, blue: 1.000, alpha: 1.0)
                : UIColor(red: 0.184, green: 0.314, blue: 0.494, alpha: 1.0)
        }
    )

    /// Circular play overlay background on album artwork.
    public static let playBadgeBackground = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 0.86)
                : UIColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 0.90)
        }
    )

    /// Default mini-player dusty-tint fallback when no artwork is extracted.
    public static let miniPlayerFallbackTint = Color(
        uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.16, green: 0.18, blue: 0.24, alpha: 1.0)
                : UIColor(red: 0.89, green: 0.85, blue: 0.88, alpha: 1.0)
        }
    )
}

/// Shared corner-radius tokens for Olien Player.
public enum OlienRadius {
    public static let small: CGFloat = 10
    public static let tile: CGFloat = 14
    public static let card: CGFloat = 16
    public static let pill: CGFloat = 22
    public static let sheet: CGFloat = 28
}

/// Friendly Olien Player panda emblem.
/// Prefers an asset named `OlienLogo` if bundled; otherwise renders a clean vector panda badge.
public struct OlienPandaLogo: View {
    public var size: CGFloat

    public init(size: CGFloat = 44) {
        self.size = size
    }

    public var body: some View {
        if let image = UIImage(named: "LaunchLogo") ?? UIImage(named: "OlienLogo") {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            Canvas { context, canvasSize in
                let w = canvasSize.width
                let h = canvasSize.height
                let ink = Color(red: 0.11, green: 0.13, blue: 0.17)
                let cheek = Color(red: 0.96, green: 0.62, blue: 0.66).opacity(0.65)
                let headphone = Color(red: 0.85, green: 0.29, blue: 0.26)

                // Soft circular badge
                let bgRect = CGRect(x: 0, y: 0, width: w, height: h)
                context.fill(Path(ellipseIn: bgRect), with: .color(Color.white))

                // Ears
                let earSize = w * 0.28
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.10, y: h * 0.10, width: earSize, height: earSize)),
                    with: .color(ink)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.62, y: h * 0.10, width: earSize, height: earSize)),
                    with: .color(ink)
                )

                // Head outline / fill
                let headRect = CGRect(x: w * 0.15, y: h * 0.22, width: w * 0.70, height: h * 0.64)
                context.fill(Path(ellipseIn: headRect), with: .color(Color.white))
                context.stroke(Path(ellipseIn: headRect), with: .color(ink.opacity(0.16)), lineWidth: max(1, w * 0.025))

                // Headphone band arc
                var arc = Path()
                arc.addArc(
                    center: CGPoint(x: w * 0.50, y: h * 0.48),
                    radius: w * 0.39,
                    startAngle: .degrees(198),
                    endAngle: .degrees(342),
                    clockwise: false
                )
                context.stroke(
                    arc,
                    with: .color(headphone),
                    style: StrokeStyle(lineWidth: max(2, w * 0.07), lineCap: .round)
                )

                // Eye patches
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.25, y: h * 0.40, width: w * 0.19, height: h * 0.22)),
                    with: .color(ink)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.56, y: h * 0.40, width: w * 0.19, height: h * 0.22)),
                    with: .color(ink)
                )

                // Eye highlights
                let eyeDot = w * 0.068
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.31, y: h * 0.455, width: eyeDot, height: eyeDot)),
                    with: .color(Color.white)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.62, y: h * 0.455, width: eyeDot, height: eyeDot)),
                    with: .color(Color.white)
                )

                // Cheeks
                let cheekW = w * 0.12
                let cheekH = h * 0.07
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.22, y: h * 0.61, width: cheekW, height: cheekH)),
                    with: .color(cheek)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.66, y: h * 0.61, width: cheekW, height: cheekH)),
                    with: .color(cheek)
                )

                // Nose
                context.fill(
                    Path(ellipseIn: CGRect(x: w * 0.455, y: h * 0.58, width: w * 0.09, height: h * 0.065)),
                    with: .color(ink)
                )

                // Smile
                var smile = Path()
                smile.move(to: CGPoint(x: w * 0.43, y: h * 0.68))
                smile.addQuadCurve(
                    to: CGPoint(x: w * 0.57, y: h * 0.68),
                    control: CGPoint(x: w * 0.50, y: h * 0.74)
                )
                context.stroke(
                    smile,
                    with: .color(ink),
                    style: StrokeStyle(lineWidth: max(1, w * 0.028), lineCap: .round)
                )
            }
            .frame(width: size, height: size)
            .shadow(color: Color.black.opacity(0.08), radius: 4, x: 0, y: 2)
        }
    }
}

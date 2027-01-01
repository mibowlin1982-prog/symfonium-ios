import Casting
import SwiftUI

/// Crisp vector Google Cast icon matching the standard rounded-screen + bottom-left broadcast arcs
/// design. Switches to a filled screen accent style when `isActive` is `true`.
public struct GoogleCastIcon: View {
    public var isActive: Bool
    public var size: CGFloat
    public var lineWidth: CGFloat?

    public init(isActive: Bool = false, size: CGFloat = 20, lineWidth: CGFloat? = nil) {
        self.isActive = isActive
        self.size = size
        self.lineWidth = lineWidth
    }

    public var body: some View {
        Canvas { context, canvasSize in
            let w = canvasSize.width
            let h = canvasSize.height
            let stroke = lineWidth ?? max(1.5, w * 0.088)
            let half = stroke / 2.0

            // Outer screen rectangle (22:18 visual ratio centered in square frame)
            let rectH = min(h - stroke, w * 0.80)
            let rectW = min(w - stroke, rectH / 0.80)
            let left = (w - rectW) / 2.0
            let top = (h - rectH) / 2.0
            let right = left + rectW
            let bottom = top + rectH
            let corner = rectH * 0.14

            // Broadcast origin at bottom-left corner of the screen
            let ox = left
            let oy = bottom
            let r1 = rectH * 0.21
            let r2 = rectH * 0.39
            let r3 = rectH * 0.57
            let frameGapRadius = r3 + stroke * 1.15

            // If connected, softly fill the upper-right screen area
            if isActive {
                var fillPath = Path()
                let innerInset = stroke * 1.15
                let fillLeft = left + innerInset
                let fillTop = top + innerInset
                let fillRight = right - innerInset
                let fillBottom = bottom - innerInset
                let fillCorner = max(1, corner * 0.55)
                fillPath.addRoundedRect(
                    in: CGRect(
                        x: fillLeft,
                        y: fillTop,
                        width: max(0, fillRight - fillLeft),
                        height: max(0, fillBottom - fillTop)
                    ),
                    cornerSize: CGSize(width: fillCorner, height: fillCorner)
                )
                context.drawLayer { layer in
                    layer.fill(fillPath, with: .foreground)
                    // Cut out broadcast corner cleanly
                    var cutout = Path()
                    cutout.addArc(
                        center: CGPoint(x: ox, y: oy),
                        radius: frameGapRadius,
                        startAngle: .degrees(270),
                        endAngle: .degrees(0),
                        clockwise: false
                    )
                    cutout.addLine(to: CGPoint(x: ox, y: oy))
                    cutout.closeSubpath()
                    layer.blendMode = .destinationOut
                    layer.fill(cutout, with: .color(.black))
                }
            }

            // Open screen frame (omitting bottom-left corner around broadcast arcs)
            var frame = Path()
            let leftStartY = max(top + corner, oy - frameGapRadius)
            let bottomStartX = min(right - corner, ox + frameGapRadius)

            frame.move(to: CGPoint(x: left, y: leftStartY))
            frame.addLine(to: CGPoint(x: left, y: top + corner))
            frame.addArc(
                tangent1End: CGPoint(x: left, y: top),
                tangent2End: CGPoint(x: left + corner, y: top),
                radius: corner
            )
            frame.addLine(to: CGPoint(x: right - corner, y: top))
            frame.addArc(
                tangent1End: CGPoint(x: right, y: top),
                tangent2End: CGPoint(x: right, y: top + corner),
                radius: corner
            )
            frame.addLine(to: CGPoint(x: right, y: bottom - corner))
            frame.addArc(
                tangent1End: CGPoint(x: right, y: bottom),
                tangent2End: CGPoint(x: right - corner, y: bottom),
                radius: corner
            )
            frame.addLine(to: CGPoint(x: bottomStartX, y: bottom))

            context.stroke(
                frame,
                with: .foreground,
                style: StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round)
            )

            // 3 concentric quarter-circle broadcast arcs
            for radius in [r1, r2, r3] {
                var arc = Path()
                arc.addArc(
                    center: CGPoint(x: ox + half * 0.25, y: oy - half * 0.25),
                    radius: radius,
                    startAngle: .degrees(270),
                    endAngle: .degrees(0),
                    clockwise: false
                )
                context.stroke(
                    arc,
                    with: .foreground,
                    style: StrokeStyle(lineWidth: stroke, lineCap: .round)
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Default leading view for tab headers inside `TopActionBar` (e.g., `◎ 所有專輯`).
public struct TopActionBarTitle: View {
    public let title: String
    public let systemImage: String

    public init(title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            Text(title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

/// Shared floating top bar with a custom leading slot and the Symfonium-style rounded pill
/// containing Filter, Cast, Search, and Settings actions.
public struct TopActionBar<Leading: View>: View {
    @Environment(CastSessionCoordinator.self) private var castCoordinator: CastSessionCoordinator?

    private let leading: Leading
    public var isFilterActive: Bool
    public var isCastConnected: Bool
    public var onFilter: (() -> Void)?
    public var onCast: (() -> Void)?
    public var onSearch: (() -> Void)?
    public var onSettings: (() -> Void)?

    public init(
        isFilterActive: Bool = false,
        isCastConnected: Bool = false,
        onFilter: (() -> Void)? = nil,
        onCast: (() -> Void)? = nil,
        onSearch: (() -> Void)? = nil,
        onSettings: (() -> Void)? = nil,
        @ViewBuilder leading: () -> Leading
    ) {
        self.isFilterActive = isFilterActive
        self.isCastConnected = isCastConnected
        self.onFilter = onFilter
        self.onCast = onCast
        self.onSearch = onSearch
        self.onSettings = onSettings
        self.leading = leading()
    }

    private var effectiveCastConnected: Bool {
        isCastConnected || (castCoordinator?.isConnected == true)
    }

    public var body: some View {
        HStack(alignment: .center, spacing: 12) {
            leading
                .layoutPriority(1)

            Spacer(minLength: 8)

            HStack(spacing: 2) {
                actionButton(
                    systemImage: isFilterActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease",
                    tint: isFilterActive ? OlienPalette.primaryAccent : .primary,
                    label: "篩選",
                    action: onFilter
                )
                Button {
                    onCast?()
                } label: {
                    GoogleCastIcon(isActive: effectiveCastConnected, size: 19)
                        .foregroundStyle(
                            onCast == nil
                                ? (effectiveCastConnected ? OlienPalette.primaryAccent : Color.primary).opacity(0.45)
                                : (effectiveCastConnected ? OlienPalette.primaryAccent : Color.primary)
                        )
                        .frame(width: 40, height: 38)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(onCast == nil)
                .accessibilityLabel(effectiveCastConnected ? "投放中" : "投放")
                actionButton(
                    systemImage: "magnifyingglass",
                    tint: .primary,
                    label: "搜尋",
                    action: onSearch
                )
                actionButton(
                    systemImage: "gearshape",
                    tint: OlienPalette.settingsAccent,
                    label: "設定",
                    action: onSettings
                )
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(OlienPalette.pillContainer)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func actionButton(
        systemImage: String,
        tint: Color,
        label: String,
        action: (() -> Void)?
    ) -> some View {
        Button {
            action?()
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(action == nil ? tint.opacity(0.45) : tint)
                .frame(width: 40, height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .accessibilityLabel(label)
    }
}

public extension TopActionBar where Leading == TopActionBarTitle {
    /// Convenience initializer for library tabs with an SF Symbol icon and bold localized title.
    init(
        title: String,
        systemImage: String,
        isFilterActive: Bool = false,
        isCastConnected: Bool = false,
        onFilter: (() -> Void)? = nil,
        onCast: (() -> Void)? = nil,
        onSearch: (() -> Void)? = nil,
        onSettings: (() -> Void)? = nil
    ) {
        self.init(
            isFilterActive: isFilterActive,
            isCastConnected: isCastConnected,
            onFilter: onFilter,
            onCast: onCast,
            onSearch: onSearch,
            onSettings: onSettings,
            leading: {
                TopActionBarTitle(title: title, systemImage: systemImage)
            }
        )
    }
}

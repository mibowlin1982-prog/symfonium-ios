import SwiftUI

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
                actionButton(
                    systemImage: isCastConnected ? "tv.badge.wifi.fill" : "tv.badge.wifi",
                    tint: isCastConnected ? OlienPalette.primaryAccent : .primary,
                    label: "投放",
                    action: onCast
                )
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

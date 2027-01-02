import Foundation
import Observation
import SwiftUI
import UIKit

// MARK: - Design Tokens (Material-3-inspired Soft Light Blue)

public enum SettingsPalette {
    /// Adaptive soft blue-white page canvas (#F7F9FF light, deep slate dark).
    public static let background = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.06, green: 0.08, blue: 0.11, alpha: 1.0)
            : UIColor(red: 0.969, green: 0.976, blue: 1.0, alpha: 1.0)
    })

    /// Adaptive rounded card row surface (#EDF0F7 light).
    public static let cardSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.12, green: 0.14, blue: 0.19, alpha: 1.0)
            : UIColor(red: 0.929, green: 0.941, blue: 0.969, alpha: 1.0)
    })

    /// Adaptive subtle inner surface / text field fill (#E6EBF5 light).
    public static let fieldSurface = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.16, green: 0.19, blue: 0.25, alpha: 1.0)
            : UIColor(red: 0.902, green: 0.922, blue: 0.961, alpha: 1.0)
    })

    /// Soft icon circle backing inside rows.
    public static let iconCircle = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.19, green: 0.23, blue: 0.30, alpha: 1.0)
            : UIColor(red: 0.965, green: 0.975, blue: 0.995, alpha: 1.0)
    })

    /// Soft tinted pill button / info banner surface (#DDE8FA light).
    public static let softAccentFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.15, green: 0.23, blue: 0.34, alpha: 1.0)
            : UIColor(red: 0.867, green: 0.910, blue: 0.980, alpha: 1.0)
    })

    /// Primary slate-blue accent for section headers, active chips & icons (#2D5173 light).
    public static let primaryAccent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.62, green: 0.78, blue: 0.96, alpha: 1.0)
            : UIColor(red: 0.176, green: 0.318, blue: 0.451, alpha: 1.0)
    })

    /// Primary dark ink for titles & row labels.
    public static let primaryText = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.93, green: 0.95, blue: 0.98, alpha: 1.0)
            : UIColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0)
    })

    /// Secondary muted ink for subtitles & descriptions.
    public static let secondaryText = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.66, green: 0.71, blue: 0.78, alpha: 1.0)
            : UIColor(red: 0.36, green: 0.40, blue: 0.47, alpha: 1.0)
    })

    /// Gap between segmented card rows inside a group.
    public static let rowGap: CGFloat = 2.5
    /// Outer corner radius of a grouped card block.
    public static let outerCornerRadius: CGFloat = 26
    /// Inner corner radius of adjacent rows inside a grouped card block.
    public static let innerCornerRadius: CGFloat = 5
}

// MARK: - Segmented Card Group & Rows

public struct SettingsGroupHeader: View {
    public let title: String
    public var isCollapsible: Bool
    @Binding public var isExpanded: Bool

    public init(
        _ title: String,
        isCollapsible: Bool = false,
        isExpanded: Binding<Bool> = .constant(true)
    ) {
        self.title = title
        self.isCollapsible = isCollapsible
        self._isExpanded = isExpanded
    }

    public var body: some View {
        Group {
            if isCollapsible {
                Button {
                    withAnimation(.snappy(duration: 0.25)) {
                        isExpanded.toggle()
                    }
                } label: {
                    headerContent
                }
                .buttonStyle(.plain)
            } else {
                headerContent
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 14)
        .padding(.bottom, 6)
    }

    private var headerContent: some View {
        HStack {
            Text(title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(SettingsPalette.primaryAccent)
            Spacer()
            if isCollapsible {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SettingsPalette.secondaryText)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Applies Material-3 segmented rounded corners based on position inside a card group.
public struct SettingsSegmentedRowShape: Shape {
    public let index: Int
    public let count: Int
    public let outerRadius: CGFloat
    public let innerRadius: CGFloat

    public init(
        index: Int,
        count: Int,
        outerRadius: CGFloat = SettingsPalette.outerCornerRadius,
        innerRadius: CGFloat = SettingsPalette.innerCornerRadius
    ) {
        self.index = index
        self.count = count
        self.outerRadius = outerRadius
        self.innerRadius = innerRadius
    }

    public func path(in rect: CGRect) -> Path {
        let isFirst = index == 0
        let isLast = index == max(0, count - 1)
        let top = isFirst ? outerRadius : innerRadius
        let bottom = isLast ? outerRadius : innerRadius
        return UnevenRoundedRectangle(
            topLeadingRadius: top,
            bottomLeadingRadius: bottom,
            bottomTrailingRadius: bottom,
            topTrailingRadius: top,
            style: .continuous
        )
        .path(in: rect)
    }
}

/// Container that renders a vertical stack of segmented rounded card rows.
public struct SettingsCardSection<Content: View>: View {
    private let title: String?
    private let footer: String?
    private let isCollapsible: Bool
    @State private var isExpanded: Bool = true
    private let content: () -> Content

    public init(
        _ title: String? = nil,
        footer: String? = nil,
        isCollapsible: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.isCollapsible = isCollapsible
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                SettingsGroupHeader(
                    title,
                    isCollapsible: isCollapsible,
                    isExpanded: $isExpanded
                )
            }

            if !isCollapsible || isExpanded {
                VStack(spacing: SettingsPalette.rowGap) {
                    content()
                }
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: SettingsPalette.outerCornerRadius,
                        style: .continuous
                    )
                )

                if let footer {
                    Text(footer)
                        .font(.footnote)
                        .foregroundStyle(SettingsPalette.secondaryText)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                }
            }
        }
    }
}

public struct SettingsLeadingIcon: View {
    public let systemName: String
    public var tint: Color

    public init(_ systemName: String, tint: Color = SettingsPalette.primaryText) {
        self.systemName = systemName
        self.tint = tint
    }

    public var body: some View {
        ZStack {
            Circle()
                .fill(SettingsPalette.iconCircle)
                .frame(width: 40, height: 40)
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(tint)
        }
    }
}

public struct SettingsRowContainer<Content: View>: View {
    private let isFirst: Bool
    private let isLast: Bool
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private let content: () -> Content

    public init(
        isFirst: Bool = false,
        isLast: Bool = false,
        horizontalPadding: CGFloat = 16,
        verticalPadding: CGFloat = 14,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isFirst = isFirst
        self.isLast = isLast
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.content = content
    }

    public var body: some View {
        let topR = isFirst ? SettingsPalette.outerCornerRadius : SettingsPalette.innerCornerRadius
        let bottomR = isLast ? SettingsPalette.outerCornerRadius : SettingsPalette.innerCornerRadius
        content()
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
            .background(
                SettingsPalette.cardSurface,
                in: UnevenRoundedRectangle(
                    topLeadingRadius: topR,
                    bottomLeadingRadius: bottomR,
                    bottomTrailingRadius: bottomR,
                    topTrailingRadius: topR,
                    style: .continuous
                )
            )
    }
}

public struct SettingsNavRowLabel: View {
    public let icon: String
    public let title: String
    public var subtitle: String?
    public var trailingText: String?
    public var iconTint: Color
    public var isFirst: Bool
    public var isLast: Bool
    public var showChevron: Bool

    public init(
        icon: String,
        title: String,
        subtitle: String? = nil,
        trailingText: String? = nil,
        iconTint: Color = SettingsPalette.primaryText,
        isFirst: Bool = false,
        isLast: Bool = false,
        showChevron: Bool = true
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.trailingText = trailingText
        self.iconTint = iconTint
        self.isFirst = isFirst
        self.isLast = isLast
        self.showChevron = showChevron
    }

    public var body: some View {
        SettingsRowContainer(isFirst: isFirst, isLast: isLast) {
            HStack(spacing: 14) {
                SettingsLeadingIcon(icon, tint: iconTint)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16.5, weight: .medium))
                        .foregroundStyle(SettingsPalette.primaryText)
                        .multilineTextAlignment(.leading)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsPalette.secondaryText)
                            .lineLimit(2)
                    }
                }

                Spacer(minLength: 8)

                if let trailingText, !trailingText.isEmpty {
                    Text(trailingText)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(SettingsPalette.secondaryText)
                        .lineLimit(1)
                }

                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsPalette.secondaryText.opacity(0.85))
                }
            }
            .contentShape(Rectangle())
        }
    }
}

public struct SettingsToggleRow: View {
    public let icon: String
    public let title: String
    public var subtitle: String?
    @Binding public var isOn: Bool
    public var isFirst: Bool
    public var isLast: Bool

    public init(
        icon: String,
        title: String,
        subtitle: String? = nil,
        isOn: Binding<Bool>,
        isFirst: Bool = false,
        isLast: Bool = false
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
        self.isFirst = isFirst
        self.isLast = isLast
    }

    public var body: some View {
        SettingsRowContainer(isFirst: isFirst, isLast: isLast) {
            HStack(spacing: 14) {
                SettingsLeadingIcon(icon)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(SettingsPalette.primaryText)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(SettingsPalette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                Toggle("", isOn: $isOn)
                    .labelsHidden()
                    .tint(SettingsPalette.primaryAccent)
            }
        }
    }
}

// MARK: - Filled Floating-Label Text Field (Screenshot 1 Style)

public struct SettingsFloatingField: View {
    public let label: String
    public let placeholder: String
    @Binding public var text: String
    public var isSecure: Bool
    public var keyboardType: UIKeyboardType
    public var autocapitalization: TextInputAutocapitalization
    public var autocorrectionDisabled: Bool
    public var isFirst: Bool
    public var isLast: Bool

    @State private var revealPassword = false

    public init(
        label: String,
        placeholder: String = "",
        text: Binding<String>,
        isSecure: Bool = false,
        keyboardType: UIKeyboardType = .default,
        autocapitalization: TextInputAutocapitalization = .sentences,
        autocorrectionDisabled: Bool = false,
        isFirst: Bool = false,
        isLast: Bool = false
    ) {
        self.label = label
        self.placeholder = placeholder
        self._text = text
        self.isSecure = isSecure
        self.keyboardType = keyboardType
        self.autocapitalization = autocapitalization
        self.autocorrectionDisabled = autocorrectionDisabled
        self.isFirst = isFirst
        self.isLast = isLast
    }

    public var body: some View {
        SettingsRowContainer(
            isFirst: isFirst,
            isLast: isLast,
            horizontalPadding: 14,
            verticalPadding: 12
        ) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(label)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SettingsPalette.secondaryText)

                        Group {
                            if isSecure && !revealPassword {
                                SecureField(placeholder, text: $text)
                            } else {
                                TextField(placeholder, text: $text)
                            }
                        }
                        .font(.system(size: 16.5))
                        .foregroundStyle(SettingsPalette.primaryText)
                        .keyboardType(keyboardType)
                        .textInputAutocapitalization(autocapitalization)
                        .autocorrectionDisabled(autocorrectionDisabled)
                    }

                    if isSecure {
                        Button {
                            revealPassword.toggle()
                        } label: {
                            Image(systemName: revealPassword ? "eye.slash" : "eye")
                                .font(.system(size: 16))
                                .foregroundStyle(SettingsPalette.secondaryText)
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    SettingsPalette.fieldSurface,
                    in: UnevenRoundedRectangle(
                        topLeadingRadius: 8,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: 8,
                        style: .continuous
                    )
                )

                Rectangle()
                    .fill(SettingsPalette.primaryText.opacity(0.65))
                    .frame(height: 1.2)
            }
        }
    }
}

// MARK: - Large Bold Page Title & Help Sheet

public struct SettingsLargeTitle: View {
    public let title: String
    public var subtitle: String?

    public init(_ title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(SettingsPalette.primaryText)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundStyle(SettingsPalette.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.bottom, 8)
    }
}

public struct SettingsHelpSheet: View {
    @Environment(\.dismiss) private var dismiss
    public let title: String
    public let items: [(heading: String, body: String)]

    public init(title: String, items: [(heading: String, body: String)]) {
        self.title = title
        self.items = items
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.heading)
                                .font(.headline)
                                .foregroundStyle(SettingsPalette.primaryAccent)
                            Text(item.body)
                                .font(.subheadline)
                                .foregroundStyle(SettingsPalette.primaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            SettingsPalette.cardSurface,
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                        )
                    }
                }
                .padding(16)
            }
            .background(SettingsPalette.background.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Settings Persistence Keys (Shared with Backup & Restore)

public enum SettingsKeys {
    // Interface
    public static let appearanceMode = "olein.ui.appearanceMode"           // system | light | dark
    public static let accentPreset = "olein.ui.accentPreset"               // blueMist | ocean | forest | sunset | plum
    public static let appThemeStyle = "olein.ui.themeStyle"                // default | midnight | warm | minimal
    public static let dynamicArtworkColors = "olein.ui.dynamicArtworkColors"
    public static let selectedAppIcon = "olein.ui.selectedAppIcon"
    public static let startupTab = "olein.ui.startupTab"
    public static let listDensity = "olein.ui.listDensity"                 // compact | standard | comfortable
    public static let albumGridColumns = "olein.ui.albumGridColumns"       // 2 | 3 | 4
    public static let showFavoriteBadges = "olein.ui.showFavoriteBadges"
    public static let showInterfaceTipBanner = "olein.ui.showTipBanner"
    public static let homeShowRecentAlbums = "olein.home.showRecentAlbums"
    public static let homeShowQuickActions = "olein.home.showQuickActions"
    public static let homeShowContinue = "olein.home.showContinue"
    public static let homeShowLastPlayed = "olein.home.showLastPlayed"
    public static let homeShowRediscover = "olein.home.showRediscover"
    public static let homeShowFavoriteSongs = "olein.home.showFavoriteSongs"
    public static let homeShowMostPlayed = "olein.home.showMostPlayed"
    public static let nowPlayingGradient = "olein.np.gradient"
    public static let nowPlayingAudioBadge = "olein.np.audioBadge"
    public static let nowPlayingSwipeSkip = "olein.np.swipeSkip"
    public static let nowPlayingAutoScrollLyrics = "olein.np.autoScrollLyrics"

    // Playback
    public static let defaultPlaybackSpeed = "olein.pb.defaultSpeed"
    public static let skipIntervalSeconds = "olein.pb.skipInterval"
    public static let autoResumeOnLaunch = "olein.pb.autoResumeOnLaunch"
    public static let rememberTrackPosition = "olein.pb.rememberTrackPosition"
    public static let outputBitPerfectHint = "olein.pb.bitPerfectHint"
    public static let outputSampleRateMode = "olein.pb.sampleRateMode"
    public static let replayGainMode = "olein.pb.replayGainMode"           // off | track | album
    public static let replayGainPreampDB = "olein.pb.replayGainPreampDB"
    public static let replayGainFallbackDB = "olein.pb.replayGainFallbackDB"
    public static let replayGainPreventClip = "olein.pb.replayGainPreventClip"
    public static let eqEnabled = "olein.pb.eqEnabled"
    public static let resumeOnHeadsetConnect = "olein.pb.resumeOnHeadset"
    public static let pauseOnRouteDisconnect = "olein.pb.pauseOnDisconnect"
    public static let defaultSleepMinutes = "olein.pb.defaultSleepMinutes"
    public static let preferLocalCache = "olein.pb.preferLocalCache"
    public static let transcodingMode = "olein.pb.transcodingMode"         // original | high | balanced
    public static let hardwareDecoding = "olein.pb.hardwareDecoding"
    public static let gaplessEnabled = "olein.pb.gaplessEnabled"
    public static let crossfadeSeconds = "olein.pb.crossfadeSeconds"
    public static let fadeOnPauseResume = "olein.pb.fadeOnPauseResume"
    public static let audioFocusBehavior = "olein.pb.audioFocus"           // pause | duck
    public static let mixWithOtherAudio = "olein.pb.mixWithOthers"
    public static let headsetDoubleClick = "olein.pb.headsetDoubleClick"
    public static let headsetTripleClick = "olein.pb.headsetTripleClick"
    public static let lockScreenExtraButton = "olein.pb.lockScreenExtra"
    public static let streamChunkKB = "olein.pb.streamChunkKB"
    public static let prebufferSeconds = "olein.pb.prebufferSeconds"
    public static let verboseDiagnostics = "olein.pb.verboseDiagnostics"

    // Offline, Cache & Downloads
    public static let offlineModeEnabled = "olein.cache.offlineMode"
    public static let wifiOnlyDownload = "olein.cache.wifiOnly"
    public static let autoCacheFavorites = "olein.cache.autoFavorites"
    public static let audioCacheLimitMB = "olein.cache.audioLimitMB"
    public static let streamCacheLimitMB = "olein.cache.streamLimitMB"
    public static let artworkCacheLimitMB = "olein.cache.artworkLimitMB"
    public static let artworkQuality = "olein.cache.artworkQuality"        // standard | high
    public static let autoEvictLRU = "olein.cache.autoEvictLRU"
    public static let prebufferNextTrack = "olein.cache.prebufferNext"

    // CarPlay & Misc
    public static let carPlayShowHome = "olein.carplay.showHome"
    public static let carPlayShowLibrary = "olein.carplay.showLibrary"
    public static let carPlayShowPlaylists = "olein.carplay.showPlaylists"
    public static let carPlayShowOffline = "olein.carplay.showOffline"
    public static let carPlayOfflineFallback = "olein.carplay.offlineFallback"
    public static let appLanguage = "olein.misc.language"                  // zh-Hant | system | en
    public static let lastScanTimestamps = "olein.sync.lastScanMap"        // JSON [serverUUID: TimeInterval]
    public static let serverOrderIDs = "olein.sources.orderIDs"            // JSON [serverUUID]
    public static let advancedTimeoutSeconds = "olein.adv.timeoutSeconds"
    public static let advancedMaxConnections = "olein.adv.maxConnections"
    public static let advancedIgnoredPatterns = "olein.adv.ignoredPatterns"

    /// All scalar keys eligible for JSON backup export/import (never contains credentials).
    public static let exportableKeys: [String] = [
        appearanceMode, accentPreset, appThemeStyle, dynamicArtworkColors, selectedAppIcon,
        startupTab, listDensity, albumGridColumns, showFavoriteBadges,
        homeShowRecentAlbums, homeShowQuickActions, homeShowContinue, homeShowLastPlayed,
        homeShowRediscover, homeShowFavoriteSongs, homeShowMostPlayed,
        nowPlayingGradient, nowPlayingAudioBadge, nowPlayingSwipeSkip, nowPlayingAutoScrollLyrics,
        defaultPlaybackSpeed, skipIntervalSeconds, autoResumeOnLaunch, rememberTrackPosition,
        outputBitPerfectHint, outputSampleRateMode,
        replayGainMode, replayGainPreampDB, replayGainFallbackDB, replayGainPreventClip, eqEnabled,
        resumeOnHeadsetConnect, pauseOnRouteDisconnect, defaultSleepMinutes,
        preferLocalCache, transcodingMode, hardwareDecoding,
        gaplessEnabled, crossfadeSeconds, fadeOnPauseResume,
        audioFocusBehavior, mixWithOtherAudio, headsetDoubleClick, headsetTripleClick,
        lockScreenExtraButton, streamChunkKB, prebufferSeconds, verboseDiagnostics,
        offlineModeEnabled, wifiOnlyDownload, autoCacheFavorites,
        audioCacheLimitMB, streamCacheLimitMB, artworkCacheLimitMB, artworkQuality,
        autoEvictLRU, prebufferNextTrack,
        carPlayShowHome, carPlayShowLibrary, carPlayShowPlaylists, carPlayShowOffline, carPlayOfflineFallback,
        appLanguage, serverOrderIDs, advancedTimeoutSeconds, advancedMaxConnections, advancedIgnoredPatterns
    ]
}

/// Persists per-server last scan timestamps and display order safely in UserDefaults.
public enum SourceMetadataStore {
    public static func loadLastScanDates() -> [UUID: Date] {
        guard let data = UserDefaults.standard.data(forKey: SettingsKeys.lastScanTimestamps),
              let raw = try? JSONDecoder().decode([String: TimeInterval].self, from: data) else {
            return [:]
        }
        var result: [UUID: Date] = [:]
        for (key, value) in raw {
            if let uuid = UUID(uuidString: key) {
                result[uuid] = Date(timeIntervalSince1970: value)
            }
        }
        return result
    }

    public static func recordScanDate(_ date: Date = Date(), for serverID: UUID) {
        var map = loadLastScanDates()
        map[serverID] = date
        let raw = Dictionary(uniqueKeysWithValues: map.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) })
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: SettingsKeys.lastScanTimestamps)
        }
    }

    public static func loadOrderIDs() -> [UUID] {
        guard let data = UserDefaults.standard.data(forKey: SettingsKeys.serverOrderIDs),
              let raw = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return raw.compactMap(UUID.init(uuidString:))
    }

    public static func saveOrderIDs(_ ids: [UUID]) {
        let raw = ids.map(\.uuidString)
        if let data = try? JSONEncoder().encode(raw) {
            UserDefaults.standard.set(data, forKey: SettingsKeys.serverOrderIDs)
        }
    }
}

/// Shared byte-size formatting helper (binary MB/GB).
public enum SettingsByteFormatter {
    public static func format(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }
}

/// Reusable async directory size utility (safe to call off main actor).
public enum DirectoryDiskUsage {
    public static func totalSize(of url: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            totalSizeSync(of: url)
        }.value
    }

    private static func totalSizeSync(of url: URL) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    public static func clearContents(of url: URL) async {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                return
            }
            for entry in entries {
                try? fm.removeItem(at: entry)
            }
        }.value
    }
}

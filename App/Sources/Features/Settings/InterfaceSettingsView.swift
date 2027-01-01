import SwiftUI

/// 介面設定 (matches screenshot `media_1798677302581_d1740dc7.jpg`).
public struct InterfaceSettingsView: View {
    @AppStorage(SettingsKeys.showInterfaceTipBanner) private var showTipBanner = true
    @AppStorage(SettingsKeys.appThemeStyle) private var themeStyle = "default"
    @AppStorage(SettingsKeys.appearanceMode) private var appearanceMode = "system"
    @AppStorage(SettingsKeys.accentPreset) private var accentPreset = "blueMist"
    @AppStorage(SettingsKeys.selectedAppIcon) private var selectedAppIcon = "panda"
    @AppStorage(SettingsKeys.dynamicArtworkColors) private var dynamicArtworkColors = true
    @AppStorage(SettingsKeys.listDensity) private var listDensity = "standard"
    @AppStorage(SettingsKeys.albumGridColumns) private var albumGridColumns = 3
    @AppStorage(SettingsKeys.showFavoriteBadges) private var showFavoriteBadges = true

    @State private var showHelp = false
    @State private var showStylePicker = false
    @State private var showCatalogSheet = false
    @State private var styleFeedback: String?

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("介面設定")

                if showTipBanner {
                    tipBanner
                }

                SettingsCardSection("應用程式樣式", isCollapsible: true) {
                    styleActionGrid
                }

                SettingsCardSection("一般", isCollapsible: true) {
                    NavigationLink {
                        ThemeAppearanceSubView(
                            appearanceMode: $appearanceMode,
                            accentPreset: $accentPreset,
                            selectedAppIcon: $selectedAppIcon,
                            dynamicArtworkColors: $dynamicArtworkColors
                        )
                    } label: {
                        SettingsNavRowLabel(
                            icon: "paintpalette",
                            title: "主題、圖示、字型與色彩",
                            trailingText: appearanceDisplayName,
                            isFirst: true
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        NavigationStartupSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "rectangle.grid.2x2",
                            title: "導航與媒體啟動",
                            subtitle: "首頁區塊顯示與預設分頁"
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        MediaListDensitySubView(
                            listDensity: $listDensity,
                            albumGridColumns: $albumGridColumns,
                            showFavoriteBadges: $showFavoriteBadges
                        )
                    } label: {
                        SettingsNavRowLabel(
                            icon: "list.bullet.rectangle",
                            title: "媒體清單",
                            trailingText: "\(albumGridColumns) 欄 • \(densityDisplayName)",
                            isLast: true
                        )
                    }
                    .buttonStyle(.plain)
                }

                SettingsCardSection("正在播放", isCollapsible: true) {
                    NavigationLink {
                        NowPlayingInterfaceSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "music.note",
                            title: "正在播放",
                            subtitle: "漸層背景、歌詞捲動、音質標籤與滑動切換",
                            isFirst: true,
                            isLast: true
                        )
                    }
                    .buttonStyle(.plain)
                }

                if let styleFeedback {
                    Text(styleFeedback)
                        .font(.footnote)
                        .foregroundStyle(SettingsPalette.primaryAccent)
                        .padding(.horizontal, 10)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showHelp = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(SettingsPalette.primaryText)
                }
            }
        }
        .sheet(isPresented: $showHelp) {
            SettingsHelpSheet(
                title: "介面設定說明",
                items: [
                    ("應用程式樣式", "快速切換內建介面風格（柔霧藍、海洋、森林、極夜），所有變更即時生效。"),
                    ("動態專輯色彩", "開啟後，正在播放與迷你播放器會自動擷取專輯封面的主色調作為漸層背景。"),
                    ("首頁區塊與密度", "可依 iPhone 17 Pro 螢幕空間調整專輯網格欄數與清單間距。")
                ]
            )
        }
        .sheet(isPresented: $showStylePicker) {
            ThemePresetPickerSheet(themeStyle: $themeStyle, accentPreset: $accentPreset, appearanceMode: $appearanceMode)
        }
        .sheet(isPresented: $showCatalogSheet) {
            ThemeCatalogSheet(themeStyle: $themeStyle, accentPreset: $accentPreset)
        }
    }

    private var tipBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "paintpalette")
                    .font(.system(size: 19))
                    .foregroundStyle(SettingsPalette.primaryAccent)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    Text("不知道從哪裡開始嗎？")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(SettingsPalette.primaryAccent)

                    Text("您不需要從頭開始建立介面。點選「變更」即可試用內建介面，或瀏覽「目錄」查看更多風格。\n以下所有設定都是選用的，您可以隨時使用它們微調結果。")
                        .font(.system(size: 14))
                        .foregroundStyle(SettingsPalette.primaryText.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("關閉") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showTipBanner = false
                    }
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SettingsPalette.primaryAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
        }
        .padding(18)
        .background(
            SettingsPalette.softAccentFill,
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
    }

    private var styleActionGrid: some View {
        VStack(spacing: SettingsPalette.rowGap) {
            HStack(spacing: 1) {
                styleActionCell(icon: "arrow.left.arrow.right", title: "變更", topLeft: true) {
                    showStylePicker = true
                }
                styleDivider
                styleActionCell(icon: "link", title: "目錄", topRight: true) {
                    showCatalogSheet = true
                }
            }
            HStack(spacing: 1) {
                styleActionCell(icon: "square.and.arrow.down", title: "匯入", bottomLeft: true) {
                    styleFeedback = "已可從「備份 & 還原」匯入完整介面設定 JSON。"
                }
                styleDivider
                styleActionCell(icon: "externaldrive", title: "保存", bottomRight: true) {
                    styleFeedback = "已儲存目前樣式：\(themeStyleDisplayName)。"
                }
            }
        }
    }

    private var styleDivider: some View {
        Rectangle()
            .fill(SettingsPalette.secondaryText.opacity(0.22))
            .frame(width: 1, height: 32)
            .background(SettingsPalette.cardSurface)
    }

    private func styleActionCell(
        icon: String,
        title: String,
        topLeft: Bool = false,
        topRight: Bool = false,
        bottomLeft: Bool = false,
        bottomRight: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                SettingsLeadingIcon(icon)
                Text(title)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(SettingsPalette.primaryText)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(
                SettingsPalette.cardSurface,
                in: UnevenRoundedRectangle(
                    topLeadingRadius: topLeft ? SettingsPalette.outerCornerRadius : SettingsPalette.innerCornerRadius,
                    bottomLeadingRadius: bottomLeft ? SettingsPalette.outerCornerRadius : SettingsPalette.innerCornerRadius,
                    bottomTrailingRadius: bottomRight ? SettingsPalette.outerCornerRadius : SettingsPalette.innerCornerRadius,
                    topTrailingRadius: topRight ? SettingsPalette.outerCornerRadius : SettingsPalette.innerCornerRadius,
                    style: .continuous
                )
            )
        }
        .buttonStyle(.plain)
    }

    private var appearanceDisplayName: String {
        switch appearanceMode {
        case "light": return "淺色"
        case "dark": return "深色"
        default: return "系統"
        }
    }

    private var densityDisplayName: String {
        switch listDensity {
        case "compact": return "緊湊"
        case "comfortable": return "寬鬆"
        default: return "標準"
        }
    }

    private var themeStyleDisplayName: String {
        switch themeStyle {
        case "midnight": return "極夜藍"
        case "warm": return "暖陽紙感"
        case "minimal": return "極簡純白"
        default: return "Olein 柔霧藍"
        }
    }
}

// MARK: - Sub-Pages

private struct ThemeAppearanceSubView: View {
    @Binding var appearanceMode: String
    @Binding var accentPreset: String
    @Binding var selectedAppIcon: String
    @Binding var dynamicArtworkColors: Bool

    private let accents: [(id: String, name: String, color: Color)] = [
        ("blueMist", "柔霧藍", Color(red: 0.24, green: 0.42, blue: 0.62)),
        ("ocean", "海洋青", Color(red: 0.14, green: 0.50, blue: 0.56)),
        ("forest", "森系綠", Color(red: 0.24, green: 0.50, blue: 0.36)),
        ("sunset", "暮光橘", Color(red: 0.72, green: 0.42, blue: 0.26)),
        ("plum", "莓果紫", Color(red: 0.48, green: 0.32, blue: 0.58))
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("主題與色彩")

                SettingsCardSection("外觀模式") {
                    SettingsRowContainer(isFirst: true, isLast: true) {
                        Picker("外觀模式", selection: $appearanceMode) {
                            Text("跟隨系統").tag("system")
                            Text("淺色").tag("light")
                            Text("深色").tag("dark")
                        }
                        .pickerStyle(.segmented)
                    }
                }

                SettingsCardSection("強調色") {
                    SettingsRowContainer(isFirst: true, isLast: true) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("選擇預設強調色")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(SettingsPalette.secondaryText)

                            HStack(spacing: 12) {
                                ForEach(accents, id: \.id) { item in
                                    Button {
                                        accentPreset = item.id
                                    } label: {
                                        VStack(spacing: 6) {
                                            Circle()
                                                .fill(item.color)
                                                .frame(width: 40, height: 40)
                                                .overlay {
                                                    if accentPreset == item.id {
                                                        Image(systemName: "checkmark")
                                                            .font(.system(size: 15, weight: .bold))
                                                            .foregroundStyle(.white)
                                                    }
                                                }
                                            Text(item.name)
                                                .font(.caption2)
                                                .foregroundStyle(SettingsPalette.primaryText)
                                        }
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                SettingsCardSection("動態色彩與圖示") {
                    SettingsToggleRow(
                        icon: "sparkles",
                        title: "動態專輯色彩",
                        subtitle: "根據目前播放的專輯封面調整漸層背景與迷你播放器色調",
                        isOn: $dynamicArtworkColors,
                        isFirst: true
                    )

                    SettingsRowContainer(isLast: true) {
                        HStack(spacing: 14) {
                            SettingsLeadingIcon("app.badge")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("應用程式圖示")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(SettingsPalette.primaryText)
                                Text("極簡熊貓 (Olein Player 預設)")
                                    .font(.caption)
                                    .foregroundStyle(SettingsPalette.secondaryText)
                            }
                            Spacer()
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(SettingsPalette.primaryAccent)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NavigationStartupSubView: View {
    @AppStorage(SettingsKeys.startupTab) private var startupTab = "home"
    @AppStorage(SettingsKeys.homeShowRecentAlbums) private var showRecent = true
    @AppStorage(SettingsKeys.homeShowQuickActions) private var showQuick = true
    @AppStorage(SettingsKeys.homeShowContinue) private var showContinue = true
    @AppStorage(SettingsKeys.homeShowLastPlayed) private var showLastPlayed = true
    @AppStorage(SettingsKeys.homeShowRediscover) private var showRediscover = true
    @AppStorage(SettingsKeys.homeShowFavoriteSongs) private var showFavSongs = true
    @AppStorage(SettingsKeys.homeShowMostPlayed) private var showMostPlayed = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("導航與媒體啟動")

                SettingsCardSection("啟動預設分頁") {
                    SettingsRowContainer(isFirst: true, isLast: true) {
                        HStack {
                            Text("開啟 App 時顯示")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("預設分頁", selection: $startupTab) {
                                Text("首頁").tag("home")
                                Text("專輯").tag("albums")
                                Text("演出者").tag("artists")
                                Text("歌曲").tag("songs")
                                Text("佇列").tag("queue")
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }
                }

                SettingsCardSection("首頁區塊顯示") {
                    SettingsToggleRow(icon: "clock", title: "最近新增的專輯", isOn: $showRecent, isFirst: true)
                    SettingsToggleRow(icon: "square.grid.3x2", title: "快速按鈕（混音/電台/佇列）", isOn: $showQuick)
                    SettingsToggleRow(icon: "play.circle", title: "繼續收聽", isOn: $showContinue)
                    SettingsToggleRow(icon: "arrow.counterclockwise", title: "上次播放的專輯", isOn: $showLastPlayed)
                    SettingsToggleRow(icon: "sparkles", title: "重新探索專輯", isOn: $showRediscover)
                    SettingsToggleRow(icon: "heart", title: "最愛的歌曲", isOn: $showFavSongs)
                    SettingsToggleRow(icon: "chart.bar", title: "最常播放的專輯", isOn: $showMostPlayed, isLast: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MediaListDensitySubView: View {
    @Binding var listDensity: String
    @Binding var albumGridColumns: Int
    @Binding var showFavoriteBadges: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("媒體清單")

                SettingsCardSection("清單密度") {
                    SettingsRowContainer(isFirst: true, isLast: true) {
                        Picker("清單密度", selection: $listDensity) {
                            Text("緊湊").tag("compact")
                            Text("標準").tag("standard")
                            Text("寬鬆").tag("comfortable")
                        }
                        .pickerStyle(.segmented)
                    }
                }

                SettingsCardSection("專輯網格") {
                    SettingsRowContainer(isFirst: true) {
                        HStack {
                            SettingsLeadingIcon("square.grid.3x3")
                            Text("每列欄數")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("每列欄數", selection: $albumGridColumns) {
                                Text("2 欄").tag(2)
                                Text("3 欄").tag(3)
                                Text("4 欄").tag(4)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 170)
                        }
                    }

                    SettingsToggleRow(
                        icon: "heart.circle",
                        title: "顯示最愛愛心標記",
                        subtitle: "在專輯封面右下角顯示收藏狀態",
                        isOn: $showFavoriteBadges,
                        isLast: true
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NowPlayingInterfaceSubView: View {
    @AppStorage(SettingsKeys.nowPlayingGradient) private var showGradient = true
    @AppStorage(SettingsKeys.nowPlayingAudioBadge) private var showAudioBadge = true
    @AppStorage(SettingsKeys.nowPlayingSwipeSkip) private var swipeSkip = true
    @AppStorage(SettingsKeys.nowPlayingAutoScrollLyrics) private var autoScrollLyrics = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("正在播放介面")

                SettingsCardSection("視覺與互動") {
                    SettingsToggleRow(
                        icon: "paintpalette",
                        title: "封面漸層背景",
                        subtitle: "使用專輯主色調繪製柔和漸層",
                        isOn: $showGradient,
                        isFirst: true
                    )
                    SettingsToggleRow(
                        icon: "waveform",
                        title: "顯示音質規格標籤",
                        subtitle: "例如 FLAC • 24-bit/96kHz",
                        isOn: $showAudioBadge
                    )
                    SettingsToggleRow(
                        icon: "hand.draw",
                        title: "滑動封面切換曲目",
                        isOn: $swipeSkip
                    )
                    SettingsToggleRow(
                        icon: "quote.bubble",
                        title: "同步歌詞自動捲動",
                        isOn: $autoScrollLyrics,
                        isLast: true
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ThemePresetPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var themeStyle: String
    @Binding var accentPreset: String
    @Binding var appearanceMode: String

    private let presets: [(id: String, name: String, desc: String, accent: String, mode: String, color: Color)] = [
        ("default", "Olein 柔霧藍", "淺藍柔和卡片與圓角清單（預設）", "blueMist", "light", Color(red: 0.24, green: 0.42, blue: 0.62)),
        ("midnight", "極夜藍", "適合夜間聆聽的深藍護眼風格", "ocean", "dark", Color(red: 0.14, green: 0.42, blue: 0.56)),
        ("warm", "暖陽紙感", "柔和暖色調與舒適對比", "sunset", "light", Color(red: 0.72, green: 0.42, blue: 0.26)),
        ("minimal", "極簡森綠", "清新低干擾的音樂專注版面", "forest", "system", Color(red: 0.24, green: 0.50, blue: 0.36))
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(presets, id: \.id) { preset in
                        Button {
                            themeStyle = preset.id
                            accentPreset = preset.accent
                            appearanceMode = preset.mode
                            dismiss()
                        } label: {
                            HStack(spacing: 14) {
                                Circle()
                                    .fill(preset.color)
                                    .frame(width: 44, height: 44)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preset.name)
                                        .font(.headline)
                                        .foregroundStyle(SettingsPalette.primaryText)
                                    Text(preset.desc)
                                        .font(.caption)
                                        .foregroundStyle(SettingsPalette.secondaryText)
                                }
                                Spacer()
                                if themeStyle == preset.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(SettingsPalette.primaryAccent)
                                        .font(.title3)
                                }
                            }
                            .padding(16)
                            .background(
                                SettingsPalette.cardSurface,
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(SettingsPalette.background.ignoresSafeArea())
            .navigationTitle("選擇應用程式樣式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
            }
        }
    }
}

private struct ThemeCatalogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var themeStyle: String
    @Binding var accentPreset: String

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("內建風格目錄", systemImage: "swatchpalette")
            } description: {
                Text("目前版本內建 4 套 Olein Player 主題風格，您可在「變更」立即套用。")
            } actions: {
                Button("套用預設柔霧藍") {
                    themeStyle = "default"
                    accentPreset = "blueMist"
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .background(SettingsPalette.background.ignoresSafeArea())
            .navigationTitle("樣式目錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

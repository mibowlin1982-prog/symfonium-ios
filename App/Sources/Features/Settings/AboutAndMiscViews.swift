import Core
import SwiftUI

// MARK: - CarPlay 設定

public struct CarPlaySettingsView: View {
    @AppStorage(SettingsKeys.carPlayShowHome) private var showHome = true
    @AppStorage(SettingsKeys.carPlayShowLibrary) private var showLibrary = true
    @AppStorage(SettingsKeys.carPlayShowPlaylists) private var showPlaylists = true
    @AppStorage(SettingsKeys.carPlayShowOffline) private var showOffline = true
    @AppStorage(SettingsKeys.carPlayOfflineFallback) private var offlineFallback = true

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("CarPlay", subtitle: "車用音訊介面與分頁設定")

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "car.fill")
                        .font(.title3)
                        .foregroundStyle(SettingsPalette.primaryAccent)
                    Text("完整 CarPlay 分頁（首頁、專輯、播放清單、歌手、歌曲、離線快取）與播放控制（隨機、重複、最愛、待播清單）需使用含 com.apple.developer.carplay-audio 權限的描述檔簽署。若僅使用免費 Apple ID 側載，車機只會顯示系統基本播放列。")
                        .font(.footnote)
                        .foregroundStyle(SettingsPalette.primaryText)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    SettingsPalette.softAccentFill,
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                )

                SettingsCardSection("車機分頁", footer: "重新連接 CarPlay 後生效。若所有分頁皆關閉，系統會保留「首頁」分頁。") {
                    SettingsToggleRow(icon: "house", title: "首頁（快速存取與最近播放）", isOn: $showHome, isFirst: true)
                    SettingsToggleRow(icon: "square.stack", title: "媒體庫（專輯、歌手、歌曲）", isOn: $showLibrary)
                    SettingsToggleRow(icon: "music.note.list", title: "播放清單", isOn: $showPlaylists)
                    SettingsToggleRow(icon: "arrow.down.circle", title: "首頁內顯示離線快取", isOn: $showOffline, isLast: true)
                }

                SettingsCardSection("連線行為") {
                    SettingsToggleRow(
                        icon: "wifi.slash",
                        title: "NAS 離線時自動切換離線分頁",
                        subtitle: "偵測無法連線伺服器時提示並顯示本機快取歌曲",
                        isOn: $offlineFallback,
                        isFirst: true,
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

// MARK: - 進階設定

public struct AdvancedSettingsView: View {
    @AppStorage(SettingsKeys.advancedTimeoutSeconds) private var timeoutSeconds = 15.0
    @AppStorage(SettingsKeys.advancedMaxConnections) private var maxConnections = 4
    @AppStorage(SettingsKeys.advancedIgnoredPatterns) private var ignoredPatterns = ServerProfile.defaultSynologyIgnoredPatterns.joined(separator: ", ")
    @AppStorage(SettingsKeys.verboseDiagnostics) private var verboseDiagnostics = false

    @State private var showResetConfirm = false
    @State private var resetMessage: String?

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("進階")

                SettingsCardSection("NAS 連線與掃描", footer: "Synology 硬碟休眠喚醒建議逾時至少 15 秒；FTP 最大並行連線數固定不超過 2。") {
                    SettingsRowContainer(isFirst: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                SettingsLeadingIcon("timer")
                                Text("連線逾時時間")
                                    .font(.system(size: 16, weight: .medium))
                                Spacer()
                                Text("\(Int(timeoutSeconds)) 秒")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                            Slider(value: $timeoutSeconds, in: 15...45, step: 5)
                                .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsRowContainer {
                        HStack {
                            SettingsLeadingIcon("point.3.connected.trianglepath.dotted")
                            Text("最大並行連線數")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Stepper("\(maxConnections)", value: $maxConnections, in: 1...4)
                                .labelsHidden()
                            Text("\(maxConnections)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(SettingsPalette.primaryAccent)
                                .frame(width: 24)
                        }
                    }

                    SettingsFloatingField(
                        label: "忽略的資料夾與檔案樣式（以逗號分隔）",
                        placeholder: "@eaDir, #recycle, .DS_Store",
                        text: $ignoredPatterns,
                        autocapitalization: .never,
                        autocorrectionDisabled: true,
                        isLast: true
                    )
                }

                SettingsCardSection("診斷與維護") {
                    SettingsToggleRow(
                        icon: "ant",
                        title: "詳細連線診斷紀錄",
                        subtitle: "記錄 WebDAV / SMB / FTP 掃描與串流事件",
                        isOn: $verboseDiagnostics,
                        isFirst: true
                    )

                    NavigationLink {
                        DiagnosticsLogView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "doc.text.magnifyingglass",
                            title: "檢視與匯出診斷紀錄 (.txt)",
                            subtitle: "查看錯誤、閃退堆疊並分享文字檔"
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        showResetConfirm = true
                    } label: {
                        SettingsNavRowLabel(
                            icon: "arrow.counterclockwise.circle",
                            title: "重設所有偏好設定",
                            subtitle: "保留媒體源與 Keychain 憑證，僅還原介面與播放設定",
                            iconTint: .red,
                            isLast: true,
                            showChevron: false
                        )
                    }
                    .buttonStyle(.plain)
                }

                if let resetMessage {
                    Text(resetMessage)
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
        .confirmationDialog(
            "確定要重設所有偏好設定？",
            isPresented: $showResetConfirm,
            titleVisibility: .visible
        ) {
            Button("重設設定", role: .destructive) {
                for key in SettingsKeys.exportableKeys {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                resetMessage = "已還原為 Olein Player 預設設定。"
            }
            Button("取消", role: .cancel) {}
        }
    }
}

// MARK: - 翻譯

public struct TranslationSettingsView: View {
    @AppStorage(SettingsKeys.appLanguage) private var appLanguage = "zh-Hant"

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("翻譯")

                SettingsCardSection("顯示語言", footer: "目前介面已完整提供繁體中文 (zh-Hant) 文案。") {
                    languageRow(id: "zh-Hant", title: "繁體中文", subtitle: "預設語言", isFirst: true)
                    languageRow(id: "system", title: "跟隨系統", subtitle: "使用 iOS 偏好語言")
                    languageRow(id: "en", title: "English", subtitle: "部分頁面仍在補齊翻譯", isLast: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }

    private func languageRow(id: String, title: String, subtitle: String, isFirst: Bool = false, isLast: Bool = false) -> some View {
        Button {
            appLanguage = id
        } label: {
            SettingsRowContainer(isFirst: isFirst, isLast: isLast) {
                HStack(spacing: 14) {
                    SettingsLeadingIcon("character.book.closed")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(SettingsPalette.primaryText)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(SettingsPalette.secondaryText)
                    }
                    Spacer()
                    if appLanguage == id {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(SettingsPalette.primaryAccent)
                            .font(.title3)
                    }
                }
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 更新日誌

public struct ChangelogView: View {
    public init() {}

    private let entries: [(version: String, date: String, notes: [String])] = [
        (
            "1.1.0 — Olein Player",
            "2026-12",
            [
                "全面更名為 Olein Player，新增極簡熊貓應用程式圖示。",
                "修正 iPhone 17 Pro (402×874) 全螢幕安全區域與啟動畫面配置。",
                "全新設定中心、管理媒體源、WebDAV/SMB/FTP 遠端資料夾瀏覽與自簽憑證 SHA-256 釘選確認。",
                "端對端串流播放管線修復：自動檔案型別提示、背景音訊、即時掃描進度與離線快取。"
            ]
        ),
        (
            "1.0.0",
            "2026-12",
            [
                "支援 Synology DS223 (WebDAV / SMB / FTP) 雙端點連線。",
                "支援 FLAC / ALAC / MP3 / AAC 解碼、10 段均衡器與 ReplayGain。",
                "支援 GRDB FTS5 全文搜尋、Chromecast 區域代理與 CarPlay 音訊架構。"
            ]
        )
    ]

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("更新日誌")

                ForEach(entries, id: \.version) { entry in
                    SettingsCardSection(entry.version) {
                        SettingsRowContainer(isFirst: true, isLast: true) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(entry.date)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.secondaryText)
                                ForEach(entry.notes, id: \.self) { note in
                                    HStack(alignment: .top, spacing: 8) {
                                        Circle()
                                            .fill(SettingsPalette.primaryAccent)
                                            .frame(width: 6, height: 6)
                                            .padding(.top, 7)
                                        Text(note)
                                            .font(.subheadline)
                                            .foregroundStyle(SettingsPalette.primaryText)
                                    }
                                }
                            }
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

// MARK: - 關於 Olein Player

public struct AboutOleinView: View {
    public init() {}

    private var versionString: String {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(ver) (\(build))"
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .fill(SettingsPalette.softAccentFill)
                            .frame(width: 96, height: 96)
                        Image(systemName: "hifispeaker.2.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(SettingsPalette.primaryAccent)
                    }

                    Text("Olein Player")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(SettingsPalette.primaryText)

                    Text("版本 \(versionString)")
                        .font(.subheadline)
                        .foregroundStyle(SettingsPalette.secondaryText)

                    Text("專為個人 NAS 無損音樂庫打造的 iOS 播放器")
                        .font(.footnote)
                        .foregroundStyle(SettingsPalette.secondaryText)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
                .background(
                    SettingsPalette.cardSurface,
                    in: RoundedRectangle(cornerRadius: 26, style: .continuous)
                )

                SettingsCardSection("核心技術與開源致謝") {
                    SettingsNavRowLabel(
                        icon: "cylinder.split.1x2",
                        title: "GRDB.swift",
                        subtitle: "本機 SQLite 與 FTS5 全文搜尋引擎",
                        isFirst: true,
                        showChevron: false
                    )
                    SettingsNavRowLabel(
                        icon: "waveform.path.ecg",
                        title: "SFBAudioEngine",
                        subtitle: "高解析無損音訊解碼引擎",
                        showChevron: false
                    )
                    SettingsNavRowLabel(
                        icon: "externaldrive.connected.to.line.below",
                        title: "AMSMB2",
                        subtitle: "SMB2 / SMB3 區域網路檔案存取",
                        showChevron: false
                    )
                    SettingsNavRowLabel(
                        icon: "tv.badge.wifi",
                        title: "Google Cast SDK",
                        subtitle: "Chromecast 區域代理串流支援",
                        isLast: true,
                        showChevron: false
                    )
                }

                SettingsCardSection("隱私與安全") {
                    SettingsRowContainer(isFirst: true, isLast: true) {
                        HStack(alignment: .top, spacing: 12) {
                            SettingsLeadingIcon("lock.shield")
                            Text("Olein Player 不收集任何遙測資料。所有伺服器帳號與密碼僅儲存於 iOS Keychain（ThisDeviceOnly），不會寫入資料庫或備份檔案。")
                                .font(.footnote)
                                .foregroundStyle(SettingsPalette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
    }
}

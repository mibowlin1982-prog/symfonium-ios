import StoreKit
import SwiftUI

/// Deep-linkable destinations inside `SettingsHubView`.
public enum SettingsDestination: Hashable, Sendable {
    case manageSources
    case syncManager
    case storage
    case backupRestore
}

/// Top-level Settings Hub matching screenshots `media_1798677240557_8bacdeda.jpg`
/// and `media_1798677339797_fefe498f.jpg`.
public struct SettingsHubView: View {
    @Environment(\.requestReview) private var requestReview
    @Environment(AppEnvironment.self) private var env

    private let initialDestination: SettingsDestination?
    @State private var path = NavigationPath()
    @State private var didPushInitial = false
    @State private var showHelp = false
    @State private var showContactSheet = false

    public init(initialDestination: SettingsDestination? = nil) {
        self.initialDestination = initialDestination
    }

    public var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SettingsLargeTitle("設定")

                    // Primary settings group (matches screenshot 3)
                    SettingsCardSection {
                        NavigationLink {
                            InterfaceSettingsView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "rectangle.grid.2x2",
                                title: "介面",
                                isFirst: true
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            PlaybackSettingsView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "playpause",
                                title: "播放"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            OfflineCacheSettingsView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "arrow.down.circle",
                                title: "離線、快取及下載"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            CarPlaySettingsView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "car",
                                title: "CarPlay"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            AdvancedSettingsView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "square.grid.2x2.fill",
                                title: "進階",
                                isLast: true
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    // 雜項 section (collapsible, matches screenshots 3 & 7)
                    SettingsCardSection("雜項", isCollapsible: true) {
                        NavigationLink(value: SettingsDestination.manageSources) {
                            SettingsNavRowLabel(
                                icon: "point.3.connected.trianglepath.dotted",
                                title: "管理媒體源",
                                trailingText: env.servers.isEmpty ? "尚未設定" : "\(env.servers.count) 個",
                                isFirst: true
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink(value: SettingsDestination.syncManager) {
                            SettingsNavRowLabel(
                                icon: "arrow.triangle.2.circlepath",
                                title: "同步管理器",
                                trailingText: isAnyScanning ? "掃描中…" : nil
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink(value: SettingsDestination.storage) {
                            SettingsNavRowLabel(
                                icon: "internaldrive",
                                title: "管理儲存空間"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink(value: SettingsDestination.backupRestore) {
                            SettingsNavRowLabel(
                                icon: "clock.arrow.circlepath",
                                title: "備份 & 還原"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            TranslationSettingsView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "character.book.closed",
                                title: "翻譯"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            DiagnosticsLogView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "doc.text.magnifyingglass",
                                title: "診斷紀錄 (.txt 匯出)",
                                subtitle: "自動記錄播放、掃描與閃退錯誤",
                                isLast: true
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    // 關於 section (collapsible, matches screenshot 7)
                    SettingsCardSection("關於", isCollapsible: true) {
                        Button {
                            requestReview()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "star",
                                title: "評分此應用程式",
                                isFirst: true
                            )
                        }
                        .buttonStyle(.plain)

                        Button {
                            showHelp = true
                        } label: {
                            SettingsNavRowLabel(
                                icon: "questionmark.circle",
                                title: "幫助"
                            )
                        }
                        .buttonStyle(.plain)

                        Button {
                            showContactSheet = true
                        } label: {
                            SettingsNavRowLabel(
                                icon: "questionmark.bubble",
                                title: "聯絡客服"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            ChangelogView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "doc.text",
                                title: "更新日誌"
                            )
                        }
                        .buttonStyle(.plain)

                        NavigationLink {
                            AboutOlienView()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "info.circle",
                                title: "關於 Olien Player",
                                isLast: true
                            )
                        }
                        .buttonStyle(.plain)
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
            .navigationDestination(for: SettingsDestination.self) { dest in
                switch dest {
                case .manageSources:
                    ManageSourcesView()
                case .syncManager:
                    SyncManagerView()
                case .storage:
                    StorageManagerView()
                case .backupRestore:
                    BackupRestoreView()
                }
            }
            .onAppear {
                if !didPushInitial, let initialDestination {
                    didPushInitial = true
                    path.append(initialDestination)
                }
            }
            .task {
                await env.reloadServers()
            }
            .sheet(isPresented: $showHelp) {
                SettingsHelpSheet(
                    title: "Olien Player 幫助",
                    items: [
                        ("快速開始", "前往「雜項 → 管理媒體源 → + 加入媒體源」，選擇 Synology NAS（預設 HTTPS 5006、資料夾 /music）並輸入帳號密碼即可開始掃描。"),
                        ("自簽憑證無法連線", "若 Synology DSM 使用自簽 HTTPS 憑證，請在編輯頁面開啟「信任自簽憑證」，按「測試連線」後核對並信任 SHA-256 指紋。"),
                        ("無法播放或掃描中斷", "可至「同步管理器」查看詳細掃描狀態或手動重新掃描。")
                    ]
                )
            }
            .sheet(isPresented: $showContactSheet) {
                SettingsHelpSheet(
                    title: "聯絡與回報",
                    items: [
                        ("問題回報", "遇到 WebDAV / SMB / FTP 連線或解碼問題時，請記下「進階」設定中的連線狀態訊息並透過 GitHub Issues 回報。"),
                        ("隱私提醒", "回報問題時請勿附上您的 NAS 密碼或完整憑證資料。")
                    ]
                )
            }
        }
    }

    private var isAnyScanning: Bool {
        env.scanStates.values.contains { $0.isScanning }
    }
}

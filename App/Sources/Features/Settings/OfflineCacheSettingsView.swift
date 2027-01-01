import AudioEngine
import Indexer
import SwiftUI

/// 離線、快取及下載 (matches screenshot `media_1798677316676_a808f88c.jpg`).
public struct OfflineCacheSettingsView: View {
    @Environment(AppEnvironment.self) private var env

    @AppStorage(SettingsKeys.offlineModeEnabled) private var offlineMode = false
    @AppStorage(SettingsKeys.wifiOnlyDownload) private var wifiOnly = true
    @AppStorage(SettingsKeys.audioCacheLimitMB) private var audioCacheLimitMB = 2048
    @AppStorage(SettingsKeys.artworkCacheLimitMB) private var artworkCacheLimitMB = 512

    @State private var audioCacheBytes: Int64 = 0
    @State private var audioTrackCount: Int = 0
    @State private var artworkCacheBytes: Int64 = 0
    @State private var showHelp = false

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("離線、快取及下載")

                SettingsCardSection {
                    NavigationLink {
                        OfflineGeneralSubView(offlineMode: $offlineMode, wifiOnly: $wifiOnly)
                    } label: {
                        SettingsNavRowLabel(
                            icon: "slider.horizontal.3",
                            title: "一般",
                            trailingText: offlineMode ? "離線模式" : (wifiOnly ? "僅 Wi-Fi" : "全部網路"),
                            isFirst: true
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        OfflineMediaSubView(
                            audioCacheLimitMB: $audioCacheLimitMB,
                            audioCacheBytes: $audioCacheBytes,
                            audioTrackCount: $audioTrackCount,
                            onRefresh: refreshStats
                        )
                    } label: {
                        SettingsNavRowLabel(
                            icon: "music.note.house",
                            title: "媒體",
                            trailingText: SettingsByteFormatter.format(audioCacheBytes)
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        OfflinePlaybackSubView()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "play.square.stack",
                            title: "播放"
                        )
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        OfflineArtworkSubView(
                            artworkCacheLimitMB: $artworkCacheLimitMB,
                            artworkCacheBytes: $artworkCacheBytes,
                            onRefresh: refreshStats
                        )
                    } label: {
                        SettingsNavRowLabel(
                            icon: "photo.on.rectangle",
                            title: "圖像",
                            trailingText: SettingsByteFormatter.format(artworkCacheBytes),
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
        .task {
            await refreshStats()
        }
        .sheet(isPresented: $showHelp) {
            SettingsHelpSheet(
                title: "離線與快取說明",
                items: [
                    ("音訊快取", "Olein Player 會使用 LRU 自動清除機制控制音訊快取大小，亦可在此手動清空。"),
                    ("專輯封面快取", "封面會於背景自動縮圖為 300px 與 1000px 儲存在本機，捲動時不阻塞主執行緒。")
                ]
            )
        }
    }

    private func refreshStats() async {
        audioCacheBytes = await env.offlineCacheManager.totalCacheSizeBytes()
        audioTrackCount = await env.offlineCacheManager.cachedTrackCount()
        let artworkDir = await env.artworkCache.cacheDirectory
        artworkCacheBytes = await DirectoryDiskUsage.totalSize(of: artworkDir)
    }
}

private struct OfflineGeneralSubView: View {
    @Binding var offlineMode: Bool
    @Binding var wifiOnly: Bool
    @AppStorage(SettingsKeys.autoEvictLRU) private var autoEvictLRU = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("一般")

                SettingsCardSection("網路與離線策略") {
                    SettingsToggleRow(
                        icon: "wifi.slash",
                        title: "離線模式",
                        subtitle: "僅瀏覽與播放已快取在本機的曲目",
                        isOn: $offlineMode,
                        isFirst: true
                    )
                    SettingsToggleRow(
                        icon: "wifi",
                        title: "僅在 Wi-Fi 下自動下載",
                        isOn: $wifiOnly
                    )
                    SettingsToggleRow(
                        icon: "trash.slash",
                        title: "超過上限時自動清除最舊快取 (LRU)",
                        isOn: $autoEvictLRU,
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

private struct OfflineMediaSubView: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var audioCacheLimitMB: Int
    @Binding var audioCacheBytes: Int64
    @Binding var audioTrackCount: Int
    let onRefresh: () async -> Void

    @AppStorage(SettingsKeys.autoCacheFavorites) private var autoCacheFavorites = false
    @State private var showClearConfirm = false
    @State private var statusMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("媒體快取")

                SettingsCardSection("目前狀態") {
                    SettingsNavRowLabel(
                        icon: "internaldrive",
                        title: "已快取音訊空間",
                        subtitle: "共 \(audioTrackCount) 首曲目",
                        trailingText: SettingsByteFormatter.format(audioCacheBytes),
                        isFirst: true,
                        isLast: true,
                        showChevron: false
                    )
                }

                SettingsCardSection("容量上限與清理") {
                    SettingsRowContainer(isFirst: true) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                SettingsLeadingIcon("externaldrive.badge.timemachine")
                                Text("離線音訊上限")
                                    .font(.system(size: 16, weight: .medium))
                                Spacer()
                                Text(limitLabel(audioCacheLimitMB))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                            Picker("上限", selection: $audioCacheLimitMB) {
                                Text("512 MB").tag(512)
                                Text("1 GB").tag(1024)
                                Text("2 GB").tag(2048)
                                Text("5 GB").tag(5120)
                                Text("10 GB").tag(10240)
                            }
                            .pickerStyle(.segmented)
                        }
                    }

                    SettingsToggleRow(
                        icon: "heart.circle",
                        title: "自動快取最愛歌曲",
                        isOn: $autoCacheFavorites
                    )

                    Button {
                        showClearConfirm = true
                    } label: {
                        SettingsNavRowLabel(
                            icon: "trash",
                            title: "清除離線音訊快取",
                            subtitle: "不會影響 NAS 原始檔案與資料庫索引",
                            iconTint: .red,
                            isLast: true,
                            showChevron: false
                        )
                    }
                    .buttonStyle(.plain)
                }

                if let statusMessage {
                    Text(statusMessage)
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
        .onChange(of: audioCacheLimitMB) { _, newValue in
            Task {
                let bytes = Int64(newValue) * 1024 * 1024
                try? await env.offlineCacheManager.setMaxCacheSizeBytes(bytes)
                await onRefresh()
            }
        }
        .confirmationDialog("確定要清除所有離線音訊快取？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清除快取", role: .destructive) {
                Task {
                    try? await env.offlineCacheManager.clearCache()
                    await onRefresh()
                    statusMessage = "已清空音訊快取。"
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func limitLabel(_ mb: Int) -> String {
        mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }
}

private struct OfflinePlaybackSubView: View {
    @AppStorage(SettingsKeys.streamCacheLimitMB) private var streamLimitMB = 1024
    @AppStorage(SettingsKeys.prebufferNextTrack) private var prebufferNext = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("播放快取")

                SettingsCardSection("串流邊播邊存") {
                    SettingsRowContainer(isFirst: true) {
                        HStack {
                            SettingsLeadingIcon("memorychip")
                            Text("串流快取上限")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("串流上限", selection: $streamLimitMB) {
                                Text("256 MB").tag(256)
                                Text("512 MB").tag(512)
                                Text("1 GB").tag(1024)
                                Text("2 GB").tag(2048)
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsToggleRow(
                        icon: "forward.frame",
                        title: "預先緩衝下一首歌曲",
                        subtitle: "降低弱網環境切歌等待時間",
                        isOn: $prebufferNext,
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

private struct OfflineArtworkSubView: View {
    @Environment(AppEnvironment.self) private var env
    @Binding var artworkCacheLimitMB: Int
    @Binding var artworkCacheBytes: Int64
    let onRefresh: () async -> Void

    @AppStorage(SettingsKeys.artworkQuality) private var artworkQuality = "high"
    @State private var showClearConfirm = false
    @State private var statusMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("圖像快取")

                SettingsCardSection("目前狀態") {
                    SettingsNavRowLabel(
                        icon: "photo.stack",
                        title: "封面快取佔用空間",
                        trailingText: SettingsByteFormatter.format(artworkCacheBytes),
                        isFirst: true,
                        isLast: true,
                        showChevron: false
                    )
                }

                SettingsCardSection("設定與清理") {
                    SettingsRowContainer(isFirst: true) {
                        HStack {
                            SettingsLeadingIcon("aspectratio")
                            Text("快取上限")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("快取上限", selection: $artworkCacheLimitMB) {
                                Text("256 MB").tag(256)
                                Text("512 MB").tag(512)
                                Text("1 GB").tag(1024)
                                Text("2 GB").tag(2048)
                            }
                            .tint(SettingsPalette.primaryAccent)
                        }
                    }

                    SettingsRowContainer {
                        HStack {
                            SettingsLeadingIcon("sparkles.rectangle.stack")
                            Text("封面縮圖畫質")
                                .font(.system(size: 16, weight: .medium))
                            Spacer()
                            Picker("畫質", selection: $artworkQuality) {
                                Text("標準").tag("standard")
                                Text("高畫質").tag("high")
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 140)
                        }
                    }

                    Button {
                        showClearConfirm = true
                    } label: {
                        SettingsNavRowLabel(
                            icon: "trash",
                            title: "清除封面圖像快取",
                            subtitle: "重新瀏覽時將從媒體源自動重建",
                            iconTint: .red,
                            isLast: true,
                            showChevron: false
                        )
                    }
                    .buttonStyle(.plain)
                }

                if let statusMessage {
                    Text(statusMessage)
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
        .confirmationDialog("確定要清除所有專輯封面快取？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清除封面快取", role: .destructive) {
                Task {
                    let artworkDir = await env.artworkCache.cacheDirectory
                    await DirectoryDiskUsage.clearContents(of: artworkDir)
                    await onRefresh()
                    statusMessage = "已清空封面圖像快取。"
                }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

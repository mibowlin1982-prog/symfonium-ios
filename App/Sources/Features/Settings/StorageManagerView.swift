import AudioEngine
import Core
import Indexer
import SwiftUI

/// 管理儲存空間 view showing live disk usage breakdown and cleanup actions.
public struct StorageManagerView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var audioBytes: Int64 = 0
    @State private var audioCount: Int = 0
    @State private var artworkBytes: Int64 = 0
    @State private var databaseBytes: Int64 = 0
    @State private var tempBytes: Int64 = 0
    @State private var isLoading = true
    @State private var confirmAction: ClearTarget?
    @State private var statusMessage: String?

    private enum ClearTarget: String, Identifiable {
        case audio
        case artwork
        case temp
        case allCaches
        var id: String { rawValue }
    }

    public init() {}

    private var totalBytes: Int64 {
        audioBytes + artworkBytes + databaseBytes + tempBytes
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("管理儲存空間")

                breakdownCard

                SettingsCardSection("分類明細與清理") {
                    storageRow(
                        icon: "music.note",
                        title: "離線音訊快取",
                        subtitle: "\(audioCount) 首快取曲目",
                        bytes: audioBytes,
                        barColor: Color(red: 0.24, green: 0.45, blue: 0.68),
                        isFirst: true
                    ) {
                        confirmAction = .audio
                    }

                    storageRow(
                        icon: "photo",
                        title: "專輯封面圖像",
                        subtitle: "300px / 1000px 縮圖快取",
                        bytes: artworkBytes,
                        barColor: Color(red: 0.28, green: 0.60, blue: 0.56)
                    ) {
                        confirmAction = .artwork
                    }

                    SettingsNavRowLabel(
                        icon: "cylinder",
                        title: "媒體庫資料庫 (SQLite)",
                        subtitle: "曲目、專輯、播放清單與搜尋索引",
                        trailingText: SettingsByteFormatter.format(databaseBytes),
                        iconTint: Color(red: 0.55, green: 0.40, blue: 0.70),
                        showChevron: false
                    )

                    storageRow(
                        icon: "doc.badge.clock",
                        title: "暫存檔案",
                        subtitle: "匯出備份與串流緩衝暫存",
                        bytes: tempBytes,
                        barColor: Color(red: 0.78, green: 0.52, blue: 0.28),
                        isLast: true
                    ) {
                        confirmAction = .temp
                    }
                }

                SettingsCardSection("快速維護") {
                    Button {
                        confirmAction = .allCaches
                    } label: {
                        SettingsNavRowLabel(
                            icon: "sparkles",
                            title: "一鍵清除所有可重建快取",
                            subtitle: "保留媒體源設定、最愛與播放紀錄",
                            iconTint: .red,
                            isFirst: true,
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
        .task {
            await refresh()
        }
        .refreshable {
            await refresh()
        }
        .confirmationDialog(
            dialogTitle,
            isPresented: Binding(
                get: { confirmAction != nil },
                set: { if !$0 { confirmAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("確定清除", role: .destructive) {
                if let target = confirmAction {
                    Task { await performClear(target) }
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var breakdownCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("已使用空間")
                    .font(.headline)
                    .foregroundStyle(SettingsPalette.secondaryText)
                Spacer()
                if isLoading {
                    ProgressView()
                } else {
                    Text(SettingsByteFormatter.format(totalBytes))
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(SettingsPalette.primaryText)
                }
            }

            GeometryReader { geo in
                let total = max(1, Double(totalBytes))
                HStack(spacing: 2) {
                    segment(ratio: Double(audioBytes) / total, width: geo.size.width, color: Color(red: 0.24, green: 0.45, blue: 0.68))
                    segment(ratio: Double(artworkBytes) / total, width: geo.size.width, color: Color(red: 0.28, green: 0.60, blue: 0.56))
                    segment(ratio: Double(databaseBytes) / total, width: geo.size.width, color: Color(red: 0.55, green: 0.40, blue: 0.70))
                    segment(ratio: Double(tempBytes) / total, width: geo.size.width, color: Color(red: 0.78, green: 0.52, blue: 0.28))
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.fieldSurface)
                .clipShape(Capsule())
            }
            .frame(height: 12)

            HStack(spacing: 14) {
                legendDot("音訊", Color(red: 0.24, green: 0.45, blue: 0.68))
                legendDot("封面", Color(red: 0.28, green: 0.60, blue: 0.56))
                legendDot("資料庫", Color(red: 0.55, green: 0.40, blue: 0.70))
                legendDot("暫存", Color(red: 0.78, green: 0.52, blue: 0.28))
            }
        }
        .padding(18)
        .background(
            SettingsPalette.cardSurface,
            in: RoundedRectangle(cornerRadius: 26, style: .continuous)
        )
    }

    @ViewBuilder
    private func segment(ratio: Double, width: CGFloat, color: Color) -> some View {
        if ratio > 0 {
            Rectangle()
                .fill(color)
                .frame(width: max(4, width * ratio))
        }
    }

    private func legendDot(_ title: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
                .font(.caption)
                .foregroundStyle(SettingsPalette.secondaryText)
        }
    }

    private func storageRow(
        icon: String,
        title: String,
        subtitle: String,
        bytes: Int64,
        barColor: Color,
        isFirst: Bool = false,
        isLast: Bool = false,
        onClear: @escaping () -> Void
    ) -> some View {
        SettingsRowContainer(isFirst: isFirst, isLast: isLast) {
            HStack(spacing: 12) {
                SettingsLeadingIcon(icon, tint: barColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(SettingsPalette.primaryText)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(SettingsPalette.secondaryText)
                }
                Spacer()
                Text(SettingsByteFormatter.format(bytes))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(SettingsPalette.secondaryText)
                if bytes > 0 {
                    Button(action: onClear) {
                        Image(systemName: "trash")
                            .font(.system(size: 15))
                            .foregroundStyle(.red)
                            .frame(width: 34, height: 34)
                            .background(SettingsPalette.iconCircle, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var dialogTitle: String {
        switch confirmAction {
        case .audio: return "清除離線音訊快取？"
        case .artwork: return "清除專輯封面快取？"
        case .temp: return "清除暫存檔案？"
        case .allCaches: return "清除所有可重建快取？"
        case nil: return ""
        }
    }

    private func refresh() async {
        isLoading = true
        defer { isLoading = false }

        audioBytes = await env.offlineCacheManager.totalCacheSizeBytes()
        audioCount = await env.offlineCacheManager.cachedTrackCount()

        let artworkDir = await env.artworkCache.cacheDirectory
        artworkBytes = await DirectoryDiskUsage.totalSize(of: artworkDir)

        let fm = FileManager.default
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            databaseBytes = await DirectoryDiskUsage.totalSize(of: appSupport)
        }
        tempBytes = await DirectoryDiskUsage.totalSize(of: fm.temporaryDirectory)
    }

    private func performClear(_ target: ClearTarget) async {
        switch target {
        case .audio:
            try? await env.offlineCacheManager.clearCache()
            statusMessage = "已清除離線音訊快取。"
        case .artwork:
            let dir = await env.artworkCache.cacheDirectory
            await DirectoryDiskUsage.clearContents(of: dir)
            statusMessage = "已清除專輯封面快取。"
        case .temp:
            await DirectoryDiskUsage.clearContents(of: FileManager.default.temporaryDirectory)
            statusMessage = "已清除暫存檔案。"
        case .allCaches:
            try? await env.offlineCacheManager.clearCache()
            let dir = await env.artworkCache.cacheDirectory
            await DirectoryDiskUsage.clearContents(of: dir)
            await DirectoryDiskUsage.clearContents(of: FileManager.default.temporaryDirectory)
            statusMessage = "已清除所有可重建快取。"
        }
        await refresh()
    }
}

import Core
import SwiftUI
import UIKit

/// Wrapper for presenting a temporary `.txt` file via `UIActivityViewController`.
private struct ExportedLogItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// Settings screen showing automatically captured errors, crashes, and diagnostic events
/// with one-tap export to a sanitized `.txt` report.
public struct DiagnosticsLogView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var lines: [String] = []
    @State private var errorsOnly = false
    @State private var logSizeBytes: Int64 = 0
    @State private var exportedItem: ExportedLogItem?
    @State private var toastMessage: String?
    @State private var showClearConfirm = false

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle(
                    "診斷紀錄",
                    subtitle: "自動記錄播放、掃描、連線錯誤與閃退堆疊，可匯出為 .txt"
                )

                // Summary & actions card
                SettingsCardSection("紀錄摘要") {
                    SettingsRowContainer(isFirst: true) {
                        HStack(spacing: 12) {
                            SettingsLeadingIcon("doc.text.magnifyingglass")
                            VStack(alignment: .leading, spacing: 2) {
                                Text("目前紀錄（\(lines.count) 筆）")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(SettingsPalette.primaryText)
                                Text("占用空間：\(formattedBytes(logSizeBytes))")
                                    .font(.caption)
                                    .foregroundStyle(SettingsPalette.secondaryText)
                            }
                            Spacer()
                            Button {
                                reload()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    SettingsToggleRow(
                        icon: "exclamationmark.triangle",
                        title: "僅顯示錯誤 / 警告 / 閃退",
                        isOn: $errorsOnly,
                        isLast: true
                    )
                    .onChange(of: errorsOnly) { _, _ in reload() }
                }

                // Primary export / copy / clear buttons
                HStack(spacing: 10) {
                    Button {
                        exportTXT()
                    } label: {
                        Label("匯出 .txt", systemImage: "square.and.arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(SettingsPalette.primaryAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        copyLogs()
                    } label: {
                        Label("複製", systemImage: "doc.on.doc")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SettingsPalette.primaryAccent)
                            .frame(height: 46)
                            .padding(.horizontal, 18)
                            .background(SettingsPalette.softAccentFill, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        showClearConfirm = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.red)
                            .frame(width: 46, height: 46)
                            .background(Color.red.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除紀錄")
                }

                if let toastMessage {
                    Text(toastMessage)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(SettingsPalette.primaryAccent)
                        .padding(.horizontal, 8)
                }

                // Log viewer
                SettingsCardSection("最新紀錄內容", footer: "匯出檔案不會包含任何 NAS 帳號、密碼或憑證金鑰。") {
                    SettingsRowContainer(isFirst: true, isLast: true, horizontalPadding: 12, verticalPadding: 12) {
                        if lines.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "checkmark.circle")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                Text(errorsOnly ? "目前沒有錯誤或閃退紀錄" : "尚無紀錄")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(lines.reversed().enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(color(for: line))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Divider().opacity(0.25)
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
        .onAppear {
            reload()
        }
        .sheet(item: $exportedItem) { item in
            ActivityShareSheet(items: [item.url])
        }
        .confirmationDialog("確定清除所有診斷紀錄？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                AppLogger.shared.clearLogs()
                reload()
                showToast("已清除所有診斷紀錄。")
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func reload() {
        lines = AppLogger.shared.recentLines(errorsOnly: errorsOnly)
        logSizeBytes = AppLogger.shared.totalLogBytes()
    }

    private func buildContextSummary() -> String {
        var info: [String] = []
        info.append("Servers configured: \(env.servers.count)")
        for server in env.servers {
            let stateDesc: String
            switch env.scanStates[server.id] ?? .idle {
            case .idle: stateDesc = "idle"
            case .scanning(let done, let total): stateDesc = "scanning(\(done)/\(total.map(String.init) ?? "?"))"
            case .finished(let added): stateDesc = "finished(added=\(added))"
            case .failed(let msg): stateDesc = "failed(\(msg))"
            }
            // Strictly omit usernames, passwords, and tokens from exported diagnostics.
            info.append("- \(server.name) | proto=\(server.protocolType.rawValue) | port=\(server.port) | tls=\(server.useTLS) | selfSigned=\(server.allowSelfSignedForHost) | scan=\(stateDesc)")
        }
        info.append("Current playback state: \(String(describing: env.playerEngine.playbackState))")
        if let track = env.playerEngine.currentTrack {
            info.append("Current track: format=\(track.audioFormat) size=\(track.fileSize) sr=\(track.sampleRate ?? 0) ch=\(track.channels ?? 0) dur=\(track.duration)")
        }
        return info.joined(separator: "\n")
    }

    private func exportTXT() {
        AppLogger.shared.info("Diagnostics", "User exported diagnostic report.")
        if let url = AppLogger.shared.exportReportFileURL(contextSummary: buildContextSummary()) {
            exportedItem = ExportedLogItem(url: url)
        } else {
            showToast("匯出失敗，請稍後再試。")
        }
    }

    private func copyLogs() {
        let text = AppLogger.shared.readAllLogText()
        UIPasteboard.general.string = text.isEmpty ? "(尚無紀錄)" : text
        showToast("已複製完整診斷紀錄至剪貼簿。")
    }

    private func color(for line: String) -> Color {
        if line.contains("[CRASH]") || line.contains("[ERROR]") {
            return .red
        }
        if line.contains("[WARN]") {
            return .orange
        }
        return SettingsPalette.primaryText
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func showToast(_ text: String) {
        withAnimation { toastMessage = text }
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if toastMessage == text {
                withAnimation { toastMessage = nil }
            }
        }
    }
}

/// UIKit share sheet wrapper for exporting `.txt` files.
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

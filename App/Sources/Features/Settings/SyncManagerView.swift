import Core
import SwiftUI

/// 同步管理器 showing per-source last scan timestamp, live `env.scanStates` progress,
/// and rescan controls.
public struct SyncManagerView: View {
    @Environment(AppEnvironment.self) private var env

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hant_TW")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("同步管理器", subtitle: "追蹤媒體源索引進度與上次掃描時間")

                Button {
                    Task { await env.rescanAll() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 16, weight: .semibold))
                        Text(anyScanning ? "正在掃描媒體庫…" : "立即同步所有媒體源")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .foregroundStyle(SettingsPalette.primaryAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(SettingsPalette.softAccentFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(anyScanning || env.servers.isEmpty)

                if env.servers.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "externaldrive.badge.questionmark")
                            .font(.system(size: 40))
                            .foregroundStyle(SettingsPalette.secondaryText)
                        Text("尚未設定任何媒體源")
                            .font(.headline)
                            .foregroundStyle(SettingsPalette.primaryText)
                        Text("請先到「管理媒體源」新增您的 Synology NAS 或 WebDAV / SMB / FTP 伺服器。")
                            .font(.footnote)
                            .foregroundStyle(SettingsPalette.secondaryText)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity)
                    .background(
                        SettingsPalette.cardSurface,
                        in: RoundedRectangle(cornerRadius: 26, style: .continuous)
                    )
                } else {
                    SettingsCardSection("媒體源同步狀態") {
                        ForEach(Array(env.servers.enumerated()), id: \.element.id) { index, server in
                            syncRow(
                                for: server,
                                isFirst: index == 0,
                                isLast: index == env.servers.count - 1
                            )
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
        .task {
            await env.reloadServers()
        }
    }

    private var anyScanning: Bool {
        env.scanStates.values.contains { $0.isScanning }
    }

    private func syncRow(for server: ServerProfile, isFirst: Bool, isLast: Bool) -> some View {
        let state = env.scanStates[server.id] ?? .idle
        let lastScan = env.lastScanDates[server.id]

        return SettingsRowContainer(isFirst: isFirst, isLast: isLast) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    SettingsLeadingIcon(protocolIcon(server.protocolType))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(server.name)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(SettingsPalette.primaryText)
                        Text("\(server.primaryHost):\(server.port) • \(server.basePath)")
                            .font(.caption)
                            .foregroundStyle(SettingsPalette.secondaryText)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button {
                        Task { await env.rescan(serverID: server.id) }
                    } label: {
                        if state.isScanning {
                            ProgressView()
                                .frame(width: 36, height: 36)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(SettingsPalette.primaryAccent)
                                .frame(width: 36, height: 36)
                                .background(SettingsPalette.softAccentFill, in: Circle())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(state.isScanning || !server.isEnabled)
                }

                Divider()
                    .opacity(0.35)

                HStack {
                    Image(systemName: "clock")
                        .font(.caption)
                        .foregroundStyle(SettingsPalette.secondaryText)
                    if let lastScan {
                        Text("上次掃描：\(dateFormatter.string(from: lastScan))")
                            .font(.caption)
                            .foregroundStyle(SettingsPalette.secondaryText)
                    } else {
                        Text("尚未掃描")
                            .font(.caption)
                            .foregroundStyle(SettingsPalette.secondaryText)
                    }
                    Spacer()
                }

                scanStateView(state)
            }
        }
    }

    @ViewBuilder
    private func scanStateView(_ state: ScanState) -> some View {
        switch state {
        case .idle:
            EmptyView()
        case .scanning(let done, let total):
            VStack(alignment: .leading, spacing: 5) {
                if let total, total > 0 {
                    ProgressView(value: Double(done), total: Double(total))
                        .tint(SettingsPalette.primaryAccent)
                    Text("掃描中：\(done) / \(total) 個檔案")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SettingsPalette.primaryAccent)
                } else {
                    ProgressView()
                        .tint(SettingsPalette.primaryAccent)
                    Text("掃描中：已處理 \(done) 個檔案…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SettingsPalette.primaryAccent)
                }
            }
        case .finished(let added):
            Label(
                added > 0 ? "掃描完成，新增/更新 \(added) 首曲目" : "掃描完成，媒體庫已為最新狀態",
                systemImage: "checkmark.circle.fill"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(.green)
        case .failed(let message):
            Label("掃描失敗：\(message)", systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private func protocolIcon(_ proto: ServerProtocol) -> String {
        switch proto {
        case .webdav: return "server.rack"
        case .smb: return "externaldrive.connected.to.line.below"
        case .ftp: return "folder.badge.gearshape"
        }
    }
}

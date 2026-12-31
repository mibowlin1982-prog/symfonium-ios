import Core
import Foundation
import Network
import SwiftUI

// MARK: - Connection Diagnostics Types (Migrated from legacy ServerManagerView)

/// Live state emitted during a server connection diagnostic test.
public enum ConnectionTestState: Sendable, Equatable {
    case idle
    case connecting(endpoint: String)
    case wakingNAS(endpoint: String)
    case succeeded(ConnectionDiagnostics)
    case failed(String)

    public var isRunning: Bool {
        switch self {
        case .connecting, .wakingNAS: return true
        case .idle, .succeeded, .failed: return false
        }
    }
}

/// Diagnostic summary returned after a successful server connection test.
public struct ConnectionDiagnostics: Sendable, Equatable {
    public let resolvedHost: String
    public let usedFallback: Bool
    public let latencyMs: Int
    public let wokeFromHibernation: Bool
    public let detailMessage: String

    public init(
        resolvedHost: String,
        usedFallback: Bool,
        latencyMs: Int,
        wokeFromHibernation: Bool,
        detailMessage: String
    ) {
        self.resolvedHost = resolvedHost
        self.usedFallback = usedFallback
        self.latencyMs = latencyMs
        self.wokeFromHibernation = wokeFromHibernation
        self.detailMessage = detailMessage
    }
}

public enum ServerValidationError: LocalizedError, Sendable, Equatable {
    case emptyName
    case emptyPrimaryHost
    case quickConnectNotSupported

    public var errorDescription: String? {
        switch self {
        case .emptyName: return "請輸入媒體源名稱。"
        case .emptyPrimaryHost: return "請輸入 IP 或主機名稱。"
        case .quickConnectNotSupported: return "WebDAV / SMB / FTP 不支援 quickconnect.to。"
        }
    }
}

/// Async TCP reachability probe preserving QuickConnect/FTP guards and 2s LAN + 15s fallback wake logic.
public enum DefaultServerConnectionTester {
    public static func probe(
        profile: ServerProfile,
        credentials: ServerCredentials?,
        onProgress: @escaping @Sendable (ConnectionTestState) -> Void
    ) async -> ConnectionTestState {
        if profile.usesQuickConnectHost {
            let state = ConnectionTestState.failed("不支援 Synology QuickConnect (quickconnect.to)，請改填 IP、DDNS 或 VPN。")
            onProgress(state)
            return state
        }

        let primary = profile.primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !primary.isEmpty else {
            let state = ConnectionTestState.failed("請輸入主要主機位址。")
            onProgress(state)
            return state
        }

        if profile.protocolType == .ftp {
            let user = (credentials?.username ?? profile.username ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if user.isEmpty || user == "guest" {
                let state = ConnectionTestState.failed("Synology FTP 需要有效的 DSM 帳號（禁止 guest 匿名登入）。")
                onProgress(state)
                return state
            }
        }

        let fallback = profile.fallbackHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFallback = fallback.map { !$0.isEmpty } ?? false

        onProgress(.connecting(endpoint: "\(primary):\(profile.port)"))
        let primaryTimeout: TimeInterval = hasFallback ? 2.0 : max(15.0, profile.connectionTimeoutSeconds)
        if let ok = await probeTCP(host: primary, port: profile.port, timeout: primaryTimeout, usedFallback: false, onProgress: onProgress) {
            onProgress(ok)
            return ok
        }

        if let fallback, !fallback.isEmpty {
            onProgress(.connecting(endpoint: "\(fallback):\(profile.port)"))
            if let ok = await probeTCP(host: fallback, port: profile.port, timeout: max(15.0, profile.connectionTimeoutSeconds), usedFallback: true, onProgress: onProgress) {
                onProgress(ok)
                return ok
            }
        }

        let fail = ConnectionTestState.failed("無法連線至 \(primary)\(hasFallback ? " 或備援主機" : "")（連接埠 \(profile.port)）。")
        onProgress(fail)
        return fail
    }

    private static func probeTCP(
        host: String,
        port: Int,
        timeout: TimeInterval,
        usedFallback: Bool,
        onProgress: @escaping @Sendable (ConnectionTestState) -> Void
    ) async -> ConnectionTestState? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return .failed("無效的連接埠：\(port)")
        }
        let endpoint = "\(host):\(port)"
        let start = ContinuousClock.now
        let wakeTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                onProgress(.wakingNAS(endpoint: endpoint))
            }
        }
        let connected = await tcpConnect(host: host, port: nwPort, timeout: timeout)
        wakeTask.cancel()
        guard connected else { return nil }

        let elapsed = start.duration(to: ContinuousClock.now)
        let ms = max(1, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
        return .succeeded(ConnectionDiagnostics(
            resolvedHost: host,
            usedFallback: usedFallback,
            latencyMs: ms,
            wokeFromHibernation: ms >= 1500,
            detailMessage: usedFallback ? "透過備援位址連線成功 (\(ms) ms)" : "透過主要位址連線成功 (\(ms) ms)"
        ))
    }

    private static func tcpConnect(host: String, port: NWEndpoint.Port, timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            let box = ConnectionBox(NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp))
            let gate = ProbeGate()
            let queue = DispatchQueue(label: "com.olien.player.tcp-probe")
            queue.asyncAfter(deadline: .now() + timeout) {
                if gate.tryComplete() {
                    box.connection.cancel()
                    continuation.resume(returning: false)
                }
            }
            box.connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.tryComplete() {
                        box.connection.cancel()
                        continuation.resume(returning: true)
                    }
                case .failed, .cancelled:
                    if gate.tryComplete() {
                        continuation.resume(returning: false)
                    }
                default:
                    break
                }
            }
            box.connection.start(queue: queue)
        }
    }
}

private final class ConnectionBox: @unchecked Sendable {
    let connection: NWConnection
    init(_ connection: NWConnection) { self.connection = connection }
}

private final class ProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    func tryComplete() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        return true
    }
}

// MARK: - ManageSourcesView (Screenshot 2: `media_1798677230531_13f48626.jpg`)

public struct ManageSourcesView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var orderedServers: [ServerProfile] = []
    @State private var showProtocolPicker = false
    @State private var editingTarget: EditingTarget?
    @State private var pendingDelete: ServerProfile?
    @State private var showHelp = false

    private enum EditingTarget: Identifiable {
        case create(proto: ServerProtocol, synology: Bool)
        case edit(ServerProfile)

        var id: String {
            switch self {
            case .create(let proto, let synology): return "new-\(proto.rawValue)-\(synology)"
            case .edit(let profile): return profile.id.uuidString
            }
        }
    }

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("管理媒體源")

                if !orderedServers.isEmpty {
                    VStack(spacing: SettingsPalette.rowGap) {
                        ForEach(Array(orderedServers.enumerated()), id: \.element.id) { index, server in
                            sourceRow(
                                server: server,
                                index: index,
                                isFirst: index == 0,
                                isLast: index == orderedServers.count - 1
                            )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: SettingsPalette.outerCornerRadius, style: .continuous))
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 40))
                            .foregroundStyle(SettingsPalette.secondaryText)
                        Text("尚未加入媒體源")
                            .font(.headline)
                            .foregroundStyle(SettingsPalette.primaryText)
                        Text("點擊下方按鈕新增您的 Synology NAS 或 WebDAV / SMB / FTP 伺服器。")
                            .font(.footnote)
                            .foregroundStyle(SettingsPalette.secondaryText)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                    .frame(maxWidth: .infinity)
                    .background(SettingsPalette.cardSurface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                }

                // Soft blue capsule "+ 加入媒體源" button (matches Screenshot 2)
                Button {
                    showProtocolPicker = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                        Text("加入媒體源")
                            .font(.system(size: 16.5, weight: .semibold))
                    }
                    .foregroundStyle(SettingsPalette.primaryAccent)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(SettingsPalette.softAccentFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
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
            await env.reloadServers()
            syncOrderFromEnv()
        }
        .onChange(of: env.servers) { _, _ in
            syncOrderFromEnv()
        }
        .sheet(isPresented: $showProtocolPicker) {
            ProtocolPickerSheet { proto, synology in
                showProtocolPicker = false
                editingTarget = .create(proto: proto, synology: synology)
            }
        }
        .sheet(item: $editingTarget) { target in
            NavigationStack {
                switch target {
                case .create(let proto, let synology):
                    SourceEditForm(
                        existingProfile: nil,
                        initialProtocol: proto,
                        synologyPreset: synology
                    )
                case .edit(let profile):
                    SourceEditForm(existingProfile: profile)
                }
            }
        }
        .sheet(isPresented: $showHelp) {
            SettingsHelpSheet(
                title: "管理媒體源說明",
                items: [
                    ("推薦設定", "Synology NAS 使用者可選擇「Synology 預設」，自動套用 WebDAV HTTPS 5006、自簽憑證信任與 /music 資料夾。"),
                    ("重新排序與管理", "點擊右側選單可編輯設定、重新掃描媒體庫、上移/下移順序或刪除媒體源。")
                ]
            )
        }
        .confirmationDialog(
            "確定刪除此媒體源？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("刪除媒體源與索引", role: .destructive) {
                if let target = pendingDelete {
                    Task {
                        await env.deleteServer(id: target.id)
                        syncOrderFromEnv()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("將同步移除本地索引紀錄與 Keychain 憑證，不會刪除 NAS 上的原始音樂檔案。")
        }
    }

    private func sourceRow(server: ServerProfile, index: Int, isFirst: Bool, isLast: Bool) -> some View {
        let scanState = env.scanStates[server.id] ?? .idle

        return SettingsRowContainer(isFirst: isFirst, isLast: isLast, horizontalPadding: 14, verticalPadding: 14) {
            HStack(spacing: 14) {
                Button {
                    editingTarget = .edit(server)
                } label: {
                    HStack(spacing: 14) {
                        SettingsLeadingIcon(
                            protocolIcon(server.protocolType),
                            tint: server.isEnabled ? SettingsPalette.primaryText : SettingsPalette.secondaryText
                        )

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(server.name)
                                    .font(.system(size: 17.5, weight: .medium))
                                    .foregroundStyle(server.isEnabled ? SettingsPalette.primaryText : SettingsPalette.secondaryText)
                                if server.useTLS && (server.pinSelfSignedTLS || server.allowSelfSignedForHost) {
                                    Image(systemName: "lock.shield.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            }

                            Text(server.primaryHost)
                                .font(.system(size: 14))
                                .foregroundStyle(SettingsPalette.secondaryText)
                                .lineLimit(1)

                            if case .scanning(let done, let total) = scanState {
                                Text(total.map { "掃描中 \(done)/\($0)…" } ?? "掃描中 \(done)…")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(SettingsPalette.primaryAccent)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                // Drag-handle glyph (=) matching Screenshot 2 — cycles order or opens quick reorder
                Menu {
                    if index > 0 {
                        Button {
                            moveServer(from: index, to: index - 1)
                        } label: {
                            Label("上移", systemImage: "arrow.up")
                        }
                    }
                    if index < orderedServers.count - 1 {
                        Button {
                            moveServer(from: index, to: index + 1)
                        } label: {
                            Label("下移", systemImage: "arrow.down")
                        }
                    }
                } label: {
                    Image(systemName: "equal")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(SettingsPalette.secondaryText)
                        .frame(width: 30, height: 34)
                }
                .disabled(orderedServers.count <= 1)

                // Overflow menu (⋮) matching Screenshot 2
                Menu {
                    Button {
                        editingTarget = .edit(server)
                    } label: {
                        Label("編輯設定", systemImage: "pencil")
                    }

                    Button {
                        Task { await env.rescan(serverID: server.id) }
                    } label: {
                        Label("重新掃描", systemImage: "arrow.clockwise")
                    }
                    .disabled(scanState.isScanning)

                    Divider()

                    Button(role: .destructive) {
                        pendingDelete = server
                    } label: {
                        Label("刪除媒體源", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .rotationEffect(.degrees(90))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(SettingsPalette.primaryText)
                        .frame(width: 30, height: 34)
                }
            }
        }
    }

    private func syncOrderFromEnv() {
        let savedOrder = SourceMetadataStore.loadOrderIDs()
        var byID = Dictionary(uniqueKeysWithValues: env.servers.map { ($0.id, $0) })
        var ordered: [ServerProfile] = []
        for id in savedOrder {
            if let s = byID.removeValue(forKey: id) {
                ordered.append(s)
            }
        }
        ordered.append(contentsOf: byID.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
        orderedServers = ordered
    }

    private func moveServer(from: Int, to: Int) {
        guard orderedServers.indices.contains(from), orderedServers.indices.contains(to) else { return }
        withAnimation(.snappy(duration: 0.2)) {
            let item = orderedServers.remove(at: from)
            orderedServers.insert(item, at: to)
            SourceMetadataStore.saveOrderIDs(orderedServers.map(\.id))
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

// MARK: - Protocol Picker Sheet

private struct ProtocolPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onSelect: (ServerProtocol, Bool) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    optionCard(
                        icon: "sparkles",
                        title: "Synology NAS（推薦預設）",
                        subtitle: "WebDAV HTTPS 5006 • 自簽憑證釘選 • /music",
                        tint: SettingsPalette.primaryAccent,
                        highlighted: true
                    ) {
                        onSelect(.webdav, true)
                    }

                    optionCard(
                        icon: "server.rack",
                        title: "WebDAV",
                        subtitle: "HTTPS 5006 / HTTP 5005 • 支援遠端與公網串流",
                        tint: SettingsPalette.primaryText,
                        highlighted: false
                    ) {
                        onSelect(.webdav, false)
                    }

                    optionCard(
                        icon: "externaldrive.connected.to.line.below",
                        title: "SMB (SMB2 / SMB3)",
                        subtitle: "連接埠 445 • 適合家中區網高速存取",
                        tint: SettingsPalette.primaryText,
                        highlighted: false
                    ) {
                        onSelect(.smb, false)
                    }

                    optionCard(
                        icon: "folder.badge.gearshape",
                        title: "FTP / FTPS",
                        subtitle: "連接埠 21 • 被動模式 TLS 連線",
                        tint: SettingsPalette.primaryText,
                        highlighted: false
                    ) {
                        onSelect(.ftp, false)
                    }
                }
                .padding(16)
            }
            .background(SettingsPalette.background.ignoresSafeArea())
            .navigationTitle("選擇媒體源類型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func optionCard(
        icon: String,
        title: String,
        subtitle: String,
        tint: Color,
        highlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                SettingsLeadingIcon(icon, tint: tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(SettingsPalette.primaryText)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(SettingsPalette.secondaryText)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(SettingsPalette.secondaryText)
            }
            .padding(16)
            .background(
                highlighted ? SettingsPalette.softAccentFill : SettingsPalette.cardSurface,
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }
}

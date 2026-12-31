import Core
import RemoteProviders
import SwiftUI
import UIKit

/// Scalloped circular badge matching Screenshot 1 (`media_1798677220713_71874336.jpg`).
private struct SourceHeroBadge: View {
    let systemName: String

    var body: some View {
        ZStack {
            Image(systemName: "seal.fill")
                .font(.system(size: 88))
                .foregroundStyle(Color(uiColor: UIColor { traits in
                    traits.userInterfaceStyle == .dark
                        ? UIColor(red: 0.30, green: 0.35, blue: 0.42, alpha: 1.0)
                        : UIColor(red: 0.39, green: 0.43, blue: 0.47, alpha: 1.0)
                }))
            Image(systemName: systemName)
                .font(.system(size: 34, weight: .regular))
                .foregroundStyle(.white)
        }
    }
}

/// Pending TLS self-signed certificate presented for user TOFU approval.
private struct PendingCertificateApproval: Identifiable, Sendable {
    let id = UUID()
    let host: String
    let port: Int
    let sha256: String
}

/// Source creation / edit form styled after Screenshot 1 (`media_1798677220713_71874336.jpg`).
public struct SourceEditForm: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env

    private let existingProfile: ServerProfile?
    private let isSynologyPreset: Bool

    @State private var name: String
    @State private var protocolType: ServerProtocol
    @State private var primaryHost: String
    @State private var fallbackHost: String
    @State private var portText: String
    @State private var useTLS: Bool
    @State private var allowSelfSigned: Bool
    @State private var pinSelfSignedTLS: Bool
    @State private var username: String
    @State private var password: String
    @State private var isEnabled: Bool
    @State private var libraryFolders: [LibraryFolder]
    @State private var profileID: UUID

    @State private var testState: ConnectionTestState = .idle
    @State private var pendingCert: PendingCertificateApproval?
    @State private var pinnedFingerprint: String?
    @State private var showFolderPicker = false
    @State private var showHelp = false
    @State private var saveError: String?
    @State private var isSaving = false
    @State private var didSaveAndScanning = false

    public init(
        existingProfile: ServerProfile? = nil,
        initialProtocol: ServerProtocol = .webdav,
        synologyPreset: Bool = false
    ) {
        self.existingProfile = existingProfile
        self.isSynologyPreset = synologyPreset

        if let profile = existingProfile {
            _profileID = State(initialValue: profile.id)
            _name = State(initialValue: profile.name)
            _protocolType = State(initialValue: profile.protocolType)
            _primaryHost = State(initialValue: profile.primaryHost)
            _fallbackHost = State(initialValue: profile.fallbackHost ?? "")
            _portText = State(initialValue: String(profile.port))
            _useTLS = State(initialValue: profile.useTLS)
            _allowSelfSigned = State(initialValue: profile.allowSelfSignedForHost)
            _pinSelfSignedTLS = State(initialValue: profile.pinSelfSignedTLS)
            _username = State(initialValue: profile.username ?? "")
            _password = State(initialValue: "")
            _isEnabled = State(initialValue: profile.isEnabled)
            _libraryFolders = State(initialValue: profile.effectiveLibraryFolders)
        } else if synologyPreset {
            let preset = ServerProfile.synologyDS223Preset(
                name: "Synology NAS",
                protocolType: .webdav,
                primaryLANHost: "",
                useTLS: true,
                pinSelfSignedTLS: true,
                basePath: "/music"
            )
            _profileID = State(initialValue: preset.id)
            _name = State(initialValue: preset.name)
            _protocolType = State(initialValue: .webdav)
            _primaryHost = State(initialValue: "")
            _fallbackHost = State(initialValue: "")
            _portText = State(initialValue: "5006")
            _useTLS = State(initialValue: true)
            _allowSelfSigned = State(initialValue: true)
            _pinSelfSignedTLS = State(initialValue: true)
            _username = State(initialValue: "")
            _password = State(initialValue: "")
            _isEnabled = State(initialValue: true)
            _libraryFolders = State(initialValue: [LibraryFolder(path: "/music", kind: .music)])
        } else {
            let defaultTLS = initialProtocol != .smb
            let defaultPort = initialProtocol.defaultPort(useTLS: defaultTLS)
            let defaultName: String
            switch initialProtocol {
            case .webdav: defaultName = "WebDAV"
            case .smb: defaultName = "SMB"
            case .ftp: defaultName = "FTP"
            }
            _profileID = State(initialValue: UUID())
            _name = State(initialValue: defaultName)
            _protocolType = State(initialValue: initialProtocol)
            _primaryHost = State(initialValue: "")
            _fallbackHost = State(initialValue: "")
            _portText = State(initialValue: String(defaultPort))
            _useTLS = State(initialValue: defaultTLS)
            _allowSelfSigned = State(initialValue: false)
            _pinSelfSignedTLS = State(initialValue: false)
            _username = State(initialValue: "")
            _password = State(initialValue: "")
            _isEnabled = State(initialValue: true)
            _libraryFolders = State(initialValue: [LibraryFolder(path: "/music", kind: .music)])
        }
    }

    private var parsedPort: Int {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(trimmed), (1...65535).contains(value) {
            return value
        }
        return protocolType.defaultPort(useTLS: useTLS)
    }

    private var hasQuickConnectError: Bool {
        ServerProfile.isQuickConnectHost(primaryHost) || ServerProfile.isQuickConnectHost(fallbackHost)
    }

    private var hasFTPGuestError: Bool {
        guard protocolType == .ftp else { return false }
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return isSynologyPreset && (trimmed.isEmpty || trimmed == "guest")
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !primaryHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !hasQuickConnectError
            && !hasFTPGuestError
            && !isSaving
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerSection

                if hasQuickConnectError {
                    quickConnectBanner
                }

                if let saveError {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.red)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                sourceSection
                connectionSection
                credentialsSection

                if protocolType != .smb {
                    securitySection
                }

                libraryFoldersSection
                diagnosticsSection

                if didSaveAndScanning, let scanState = env.scanStates[profileID] {
                    savedScanBanner(scanState)
                }

                actionButtons
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 44)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSaving ? "儲存中…" : "儲存") {
                    Task { await saveSource() }
                }
                .fontWeight(.semibold)
                .disabled(!canSubmit)
            }
        }
        .onAppear {
            loadInitialKeychainAndPin()
        }
        .onChange(of: primaryHost) { _, _ in
            refreshPinnedFingerprint()
        }
        .onChange(of: portText) { _, _ in
            refreshPinnedFingerprint()
        }
        .sheet(isPresented: $showFolderPicker) {
            RemoteFolderPickerView(
                serverProfile: buildProfile(),
                credentials: buildCredentials(),
                initialPath: "/",
                onSelectFolder: { path in
                    addFolderIfNeeded(path)
                }
            )
        }
        .sheet(isPresented: $showHelp) {
            SettingsHelpSheet(
                title: "媒體源設定說明",
                items: [
                    ("Synology WebDAV 建議設定", "預設連接埠 HTTPS 5006、資料夾 /music。若 NAS 使用自簽憑證，請開啟「信任自簽憑證」並在測試連線時確認 SHA-256 指紋。"),
                    ("不支援 QuickConnect", "quickconnect.to 無法提供 WebDAV / SMB / FTP 串流，請改填區域網路 IP（如 192.168.1.100）、公網 IP、DDNS 或 Tailscale/WireGuard 位址。"),
                    ("雙端點備援", "在「備援位址」填入 DDNS 或 VPN 主機名稱，外出離開家中 Wi-Fi 時會自動切換。")
                ]
            )
        }
        .alert(item: $pendingCert) { cert in
            Alert(
                title: Text("信任自簽憑證？"),
                message: Text(
                    "伺服器 \(cert.host):\(cert.port) 使用自簽 TLS 憑證。\n\nSHA-256 指紋：\n\(formatFingerprint(cert.sha256))\n\n確認後將釘選於 Keychain 並立即重試連線。"
                ),
                primaryButton: .default(Text("信任並重試")) {
                    do {
                        try env.trustCertificate(sha256: cert.sha256, forHost: cert.host, port: cert.port)
                        allowSelfSigned = true
                        pinSelfSignedTLS = true
                        pinnedFingerprint = cert.sha256
                        Task { await runConnectionTest() }
                    } catch {
                        testState = .failed("無法儲存憑證指紋：\(error.localizedDescription)")
                    }
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    // MARK: - Header (Screenshot 1)

    private var headerSection: some View {
        VStack(spacing: 10) {
            SourceHeroBadge(systemName: protocolIcon)
                .padding(.top, 6)

            Text(protocolTitle)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(SettingsPalette.primaryText)

            Text("Olien Player 會在更新時測試已變更的參數。請確認媒體源在線上。")
                .font(.system(size: 14))
                .foregroundStyle(SettingsPalette.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)

            Button {
                showHelp = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.circle")
                    Text("幫助")
                }
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(SettingsPalette.primaryAccent)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(SettingsPalette.softAccentFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .padding(.bottom, 6)
    }

    private var quickConnectBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text("不支援 QuickConnect 網址")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                Text("Synology QuickConnect 無法用於 WebDAV / SMB / FTP。請改填區網 IP、公網 IP、DDNS 或 VPN 主機名稱。")
                    .font(.caption)
                    .foregroundStyle(SettingsPalette.secondaryText)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - Form Sections

    private var sourceSection: some View {
        SettingsCardSection("媒體源") {
            SettingsFloatingField(
                label: "顯示名稱",
                placeholder: "WebDAV",
                text: $name,
                isFirst: true
            )

            SettingsRowContainer {
                HStack {
                    SettingsLeadingIcon(protocolIcon)
                    Text("通訊協定")
                        .font(.system(size: 16, weight: .medium))
                    Spacer()
                    Picker("通訊協定", selection: $protocolType) {
                        Text("WebDAV").tag(ServerProtocol.webdav)
                        Text("SMB").tag(ServerProtocol.smb)
                        Text("FTP").tag(ServerProtocol.ftp)
                    }
                    .tint(SettingsPalette.primaryAccent)
                    .onChange(of: protocolType) { _, newProto in
                        let nextTLS = newProto == .smb ? false : useTLS
                        useTLS = nextTLS
                        if newProto == .smb {
                            allowSelfSigned = false
                            pinSelfSignedTLS = false
                        }
                        portText = String(newProto.defaultPort(useTLS: nextTLS))
                        testState = .idle
                    }
                }
            }

            SettingsToggleRow(
                icon: "power",
                title: "啟用此媒體源",
                isOn: $isEnabled,
                isLast: true
            )
        }
    }

    private var connectionSection: some View {
        SettingsCardSection(
            "連線資訊",
            footer: "在家時優先連線主要位址以避開 NAT Loopback，外出時會自動改用備援位址。"
        ) {
            SettingsFloatingField(
                label: "IP或hostname",
                placeholder: "111.185.72.10 或 192.168.1.100",
                text: $primaryHost,
                keyboardType: .URL,
                autocapitalization: .never,
                autocorrectionDisabled: true,
                isFirst: true
            )

            SettingsFloatingField(
                label: "端口",
                placeholder: "5006",
                text: $portText,
                keyboardType: .numberPad,
                autocapitalization: .never,
                autocorrectionDisabled: true
            )

            SettingsFloatingField(
                label: "備援位址（DDNS / VPN，選填）",
                placeholder: "my-nas.synology.me",
                text: $fallbackHost,
                keyboardType: .URL,
                autocapitalization: .never,
                autocorrectionDisabled: true,
                isLast: true
            )
        }
    }

    private var credentialsSection: some View {
        SettingsCardSection(
            "帳號驗證",
            footer: "帳號密碼僅加密儲存於 iOS Keychain (ThisDeviceOnly)。"
        ) {
            SettingsFloatingField(
                label: "帳號",
                placeholder: "DSM 使用者帳號",
                text: $username,
                autocapitalization: .never,
                autocorrectionDisabled: true,
                isFirst: true
            )

            SettingsFloatingField(
                label: "密碼",
                placeholder: "請輸入密碼",
                text: $password,
                isSecure: true,
                autocapitalization: .never,
                autocorrectionDisabled: true,
                isLast: !hasFTPGuestError
            )

            if hasFTPGuestError {
                SettingsRowContainer(isLast: true) {
                    Label(
                        "Synology FTP 禁止空白或 guest 匿名登入，請輸入有效帳號。",
                        systemImage: "exclamationmark.circle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }
        }
    }

    private var securitySection: some View {
        SettingsCardSection("安全性與憑證") {
            SettingsToggleRow(
                icon: "lock",
                title: protocolType == .webdav ? "使用 HTTPS" : "使用 FTPS (TLS)",
                subtitle: protocolType == .webdav ? "Synology WebDAV HTTPS 預設埠 5006" : "加密控制與資料通道",
                isOn: Binding(
                    get: { useTLS },
                    set: { newValue in
                        useTLS = newValue
                        if protocolType == .webdav {
                            portText = String(ServerProtocol.webdav.defaultPort(useTLS: newValue))
                        }
                        if !newValue {
                            allowSelfSigned = false
                            pinSelfSignedTLS = false
                        }
                        testState = .idle
                    }
                ),
                isFirst: true,
                isLast: !useTLS
            )

            if useTLS {
                SettingsToggleRow(
                    icon: "lock.shield",
                    title: "信任自簽憑證",
                    subtitle: "允許連線並於測試時提示確認 SHA-256 指紋",
                    isOn: Binding(
                        get: { allowSelfSigned || pinSelfSignedTLS },
                        set: { enabled in
                            allowSelfSigned = enabled
                            pinSelfSignedTLS = enabled
                            testState = .idle
                        }
                    ),
                    isLast: pinnedFingerprint == nil
                )

                if let pinnedFingerprint {
                    SettingsRowContainer(isLast: true) {
                        HStack(spacing: 12) {
                            SettingsLeadingIcon("checkmark.shield.fill", tint: .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("已釘選憑證指紋")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                                Text(formatFingerprint(pinnedFingerprint))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(SettingsPalette.secondaryText)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("撤銷") {
                                let host = primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
                                try? env.tlsTrustPolicy.revokeTrust(forHost: host, port: parsedPort)
                                self.pinnedFingerprint = nil
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 媒體庫 Folder Cards (Screenshot 1 Style)

    private var libraryFoldersSection: some View {
        SettingsCardSection("媒體庫") {
            ForEach(Array(libraryFolders.enumerated()), id: \.element.id) { index, folder in
                folderCardRow(
                    folder: folder,
                    index: index,
                    isFirst: index == 0
                )
            }

            Button {
                showFolderPicker = true
            } label: {
                SettingsRowContainer(isFirst: libraryFolders.isEmpty, isLast: true) {
                    HStack(spacing: 12) {
                        Image(systemName: "plus")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(SettingsPalette.primaryText)
                            .frame(width: 36, height: 36)
                        Text("新增資料夾")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(SettingsPalette.primaryText)
                        Spacer()
                        Image(systemName: "folder.badge.plus")
                            .foregroundStyle(SettingsPalette.primaryAccent)
                    }
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func folderCardRow(folder: LibraryFolder, index: Int, isFirst: Bool) -> some View {
        let displayPath = folder.path.hasPrefix("/") && folder.path.count > 1
            ? String(folder.path.dropFirst())
            : folder.path

        return SettingsRowContainer(isFirst: isFirst, isLast: false, horizontalPadding: 14, verticalPadding: 14) {
            VStack(spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(SettingsPalette.softAccentFill)
                            .frame(width: 44, height: 44)
                        Image(systemName: "folder")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(SettingsPalette.primaryAccent)
                    }

                    Text(displayPath)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(SettingsPalette.primaryText)
                        .lineLimit(1)

                    Spacer()

                    if libraryFolders.count > 1 {
                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                libraryFolders.removeAll { $0.id == folder.id }
                            }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 17))
                                .foregroundStyle(SettingsPalette.primaryText.opacity(0.8))
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Segmented 音樂 / 有聲書 capsule chips (matches Screenshot 1)
                HStack(spacing: 10) {
                    kindChip(kind: .music, selected: folder.kind == .music) {
                        libraryFolders[index].kind = .music
                    }
                    kindChip(kind: .audiobook, selected: folder.kind == .audiobook) {
                        libraryFolders[index].kind = .audiobook
                    }
                }
                .padding(.leading, 52)
            }
        }
    }

    private func kindChip(kind: MediaLibraryKind, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(kind.displayName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(selected ? Color.white : SettingsPalette.primaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(
                    selected ? SettingsPalette.primaryAccent : SettingsPalette.fieldSurface,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Diagnostics & Action Buttons

    private var diagnosticsSection: some View {
        VStack(spacing: 10) {
            switch testState {
            case .idle:
                EmptyView()
            case .connecting(let endpoint):
                statusCard(
                    icon: "arrow.triangle.2.circlepath",
                    color: SettingsPalette.primaryAccent,
                    title: "正在連線至 \(endpoint)…",
                    detail: "驗證協定與帳戶權限中"
                )
            case .wakingNAS(let endpoint):
                statusCard(
                    icon: "powersleep",
                    color: .orange,
                    title: "喚醒 NAS…",
                    detail: "正在等待 \(endpoint) 硬碟從休眠轉動喚醒（最多 15 秒）"
                )
            case .succeeded(let diagnostics):
                statusCard(
                    icon: "checkmark.circle.fill",
                    color: .green,
                    title: "連線成功（\(diagnostics.latencyMs) ms）",
                    detail: diagnostics.detailMessage
                )
            case .failed(let message):
                VStack(spacing: 10) {
                    statusCard(
                        icon: "xmark.circle.fill",
                        color: .red,
                        title: "連線失敗",
                        detail: message
                    )
                    if useTLS && protocolType == .webdav && !allowSelfSigned && isTLSErrorMessage(message) {
                        Button {
                            allowSelfSigned = true
                            pinSelfSignedTLS = true
                            Task { await runConnectionTest() }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "lock.shield")
                                Text("啟用「信任自簽憑證」並重試")
                                    .font(.system(size: 14.5, weight: .semibold))
                            }
                            .foregroundStyle(SettingsPalette.primaryAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(SettingsPalette.softAccentFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func statusCard(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if testState.isRunning {
                ProgressView()
                    .tint(color)
                    .padding(.top, 2)
            } else {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(color)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(color)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(SettingsPalette.secondaryText)
            }
            Spacer()
        }
        .padding(14)
        .background(
            color.opacity(0.09),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
    }

    @ViewBuilder
    private func savedScanBanner(_ state: ScanState) -> some View {
        HStack(spacing: 10) {
            switch state {
            case .scanning(let done, let total):
                ProgressView()
                Text(total.map { "已儲存並開始掃描：\($0 > 0 ? "\(done)/\($0)" : "\(done)")" } ?? "已儲存，正在掃描 \(done) 個檔案…")
                    .font(.subheadline.weight(.medium))
            case .finished(let added):
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("掃描完成，新增/更新 \(added) 首曲目")
                    .font(.subheadline.weight(.medium))
            case .failed(let msg):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Text("掃描失敗：\(msg)")
                    .font(.caption)
            case .idle:
                EmptyView()
            }
            Spacer()
        }
        .padding(14)
        .background(SettingsPalette.softAccentFill, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button {
                Task { await runConnectionTest() }
            } label: {
                HStack(spacing: 8) {
                    if testState.isRunning {
                        ProgressView()
                            .tint(SettingsPalette.primaryAccent)
                    } else {
                        Image(systemName: "network")
                    }
                    Text(testState.isRunning ? "測試中…" : "測試連線")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(SettingsPalette.primaryAccent)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(SettingsPalette.softAccentFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(primaryHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasQuickConnectError || testState.isRunning)

            Button {
                Task { await saveSource() }
            } label: {
                HStack(spacing: 8) {
                    if isSaving {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "checkmark")
                    }
                    Text(isSaving ? "儲存中…" : "儲存")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(
                    canSubmit ? SettingsPalette.primaryAccent : SettingsPalette.secondaryText.opacity(0.4),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
        }
        .padding(.top, 4)
    }

    // MARK: - Helpers & Actions

    private var protocolIcon: String {
        switch protocolType {
        case .webdav: return "server.rack"
        case .smb: return "externaldrive.connected.to.line.below"
        case .ftp: return "folder.badge.gearshape"
        }
    }

    private var protocolTitle: String {
        switch protocolType {
        case .webdav: return isSynologyPreset ? "Synology WebDAV" : "WebDAV"
        case .smb: return "SMB"
        case .ftp: return "FTP"
        }
    }

    private func loadInitialKeychainAndPin() {
        if let existing = existingProfile,
           let creds = try? env.keychainStore.loadCredentials(forServerID: existing.id) {
            if username.isEmpty { username = creds.username }
            password = creds.password
        }
        refreshPinnedFingerprint()
    }

    private func refreshPinnedFingerprint() {
        let host = primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            pinnedFingerprint = nil
            return
        }
        pinnedFingerprint = try? env.tlsTrustPolicy.trustedSHA256(forHost: host, port: parsedPort)
    }

    private func addFolderIfNeeded(_ path: String) {
        let normalized = RemotePathUtilities.normalizePath(path)
        guard !libraryFolders.contains(where: { RemotePathUtilities.normalizePath($0.path) == normalized }) else {
            return
        }
        withAnimation(.snappy(duration: 0.2)) {
            libraryFolders.append(LibraryFolder(path: normalized, kind: .music))
        }
    }

    private func buildCredentials() -> ServerCredentials? {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if user.isEmpty && password.isEmpty {
            return nil
        }
        return ServerCredentials(username: user, password: password)
    }

    private func buildProfile() -> ServerProfile {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFallback = fallbackHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let validFolders = libraryFolders.isEmpty
            ? [LibraryFolder(path: "/music", kind: .music)]
            : libraryFolders
        let primaryFolderPath = validFolders.first?.path ?? "/music"

        return ServerProfile(
            id: profileID,
            name: trimmedName.isEmpty ? protocolTitle : trimmedName,
            protocolType: protocolType,
            primaryHost: trimmedHost,
            fallbackHost: trimmedFallback.isEmpty ? nil : trimmedFallback,
            port: parsedPort,
            useTLS: protocolType == .smb ? false : useTLS,
            pinSelfSignedTLS: protocolType == .smb ? false : (useTLS && (pinSelfSignedTLS || allowSelfSigned)),
            allowSelfSignedForHost: protocolType == .smb ? false : (useTLS && allowSelfSigned),
            basePath: RemotePathUtilities.normalizePath(primaryFolderPath),
            libraryFolders: validFolders,
            username: trimmedUser.isEmpty ? nil : trimmedUser,
            connectionTimeoutSeconds: max(15.0, existingProfile?.connectionTimeoutSeconds ?? 15.0),
            maxConcurrentConnections: protocolType.defaultMaxConcurrentConnections,
            ignoredDirectoryPatterns: existingProfile?.ignoredDirectoryPatterns ?? ServerProfile.defaultSynologyIgnoredPatterns,
            isEnabled: isEnabled,
            createdAt: existingProfile?.createdAt ?? Date(),
            updatedAt: Date()
        )
    }

    private func runConnectionTest() async {
        let profile = buildProfile()
        let endpointLabel = "\(profile.primaryHost):\(profile.port)"
        testState = .connecting(endpoint: endpointLabel)

        let wakeTimer = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled && testState.isRunning {
                testState = .wakingNAS(endpoint: endpointLabel)
            }
        }

        let started = ContinuousClock.now
        defer { wakeTimer.cancel() }

        do {
            let caps = try await env.testConnection(profile, credentials: buildCredentials())
            wakeTimer.cancel()
            let elapsed = started.duration(to: ContinuousClock.now)
            let ms = max(1, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
            let resolved = caps.resolvedHost ?? profile.primaryHost
            let detail = caps.usedFallbackHost
                ? "透過備援位址 \(resolved) 連線成功"
                : "透過 \(resolved) 連線成功"
            let rangeNote = caps.supportsRangeRequests ? " • 支援 Range 串流" : ""
            testState = .succeeded(ConnectionDiagnostics(
                resolvedHost: resolved,
                usedFallback: caps.usedFallbackHost,
                latencyMs: ms,
                wokeFromHibernation: ms >= 1500,
                detailMessage: detail + rangeNote
            ))
            refreshPinnedFingerprint()
        } catch let error as RemoteProviderError {
            wakeTimer.cancel()
            switch error {
            case .tlsUntrusted(let host, let port, let sha256):
                let targetHost = host.isEmpty ? profile.primaryHost : host
                let targetPort = port > 0 ? port : profile.port
                if let sha256, !sha256.isEmpty {
                    pendingCert = PendingCertificateApproval(
                        host: targetHost,
                        port: targetPort,
                        sha256: sha256
                    )
                    testState = .failed("伺服器使用未信任的自簽憑證，請確認 SHA-256 指紋後信任並重試。")
                } else {
                    testState = .failed("TLS 憑證驗證失敗：\(error.localizedDescription)")
                }
            default:
                testState = .failed(error.localizedDescription)
            }
        } catch {
            wakeTimer.cancel()
            testState = .failed(error.localizedDescription)
        }
    }

    private func saveSource() async {
        isSaving = true
        saveError = nil
        defer { isSaving = false }

        let profile = buildProfile()
        do {
            try await env.saveServer(profile, credentials: buildCredentials())
            didSaveAndScanning = true
            try? await Task.sleep(for: .milliseconds(450))
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func isTLSErrorMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("tls")
            || lower.contains("ssl")
            || lower.contains("-1200")
            || lower.contains("憑證")
            || lower.contains("certificate")
    }

    private func formatFingerprint(_ hex: String) -> String {
        let cleaned = hex.replacingOccurrences(of: ":", with: "").uppercased()
        var pairs: [String] = []
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let end = cleaned.index(idx, offsetBy: 2, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            pairs.append(String(cleaned[idx..<end]))
            idx = end
        }
        return pairs.joined(separator: ":")
    }
}

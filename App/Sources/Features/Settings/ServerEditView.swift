import Core
import Foundation
import SwiftUI

/// Server setup and edit form with one-tap Synology NAS (DSM 7) preset,
/// dual LAN/DDNS host fields, TLS self-signed pinning, QuickConnect validation,
/// and connection test diagnostics with `.wakingNAS` ("Waking NAS...") feedback.
public struct ServerEditView: View {
    @Environment(\.dismiss) private var dismiss

    private let existingProfile: ServerProfile?
    private let onSave: (ServerProfile, String) async throws -> Void
    private let onTestConnection: (
        ServerProfile,
        String,
        @escaping @Sendable (ConnectionTestState) -> Void
    ) async -> ConnectionTestState

    @State private var name: String
    @State private var protocolType: ServerProtocol
    @State private var primaryHost: String
    @State private var fallbackHost: String
    @State private var port: Int
    @State private var useTLS: Bool
    @State private var pinSelfSignedTLS: Bool
    @State private var basePath: String
    @State private var username: String
    @State private var password: String
    @State private var isEnabled: Bool
    @State private var isSynologyPresetActive: Bool

    @State private var testState: ConnectionTestState = .idle
    @State private var saveError: String?
    @State private var isSaving = false

    public init(
        existingProfile: ServerProfile?,
        initialPassword: String,
        applySynologyPresetOnAppear: Bool = false,
        onSave: @escaping (ServerProfile, String) async throws -> Void,
        onTestConnection: @escaping (
            ServerProfile,
            String,
            @escaping @Sendable (ConnectionTestState) -> Void
        ) async -> ConnectionTestState
    ) {
        self.existingProfile = existingProfile
        self.onSave = onSave
        self.onTestConnection = onTestConnection

        if let profile = existingProfile {
            _name = State(initialValue: profile.name)
            _protocolType = State(initialValue: profile.protocolType)
            _primaryHost = State(initialValue: profile.primaryHost)
            _fallbackHost = State(initialValue: profile.fallbackHost ?? "")
            _port = State(initialValue: profile.port)
            _useTLS = State(initialValue: profile.useTLS)
            _pinSelfSignedTLS = State(initialValue: profile.pinSelfSignedTLS)
            _basePath = State(initialValue: profile.basePath)
            _username = State(initialValue: profile.username ?? "")
            _password = State(initialValue: initialPassword)
            _isEnabled = State(initialValue: profile.isEnabled)
            _isSynologyPresetActive = State(
                initialValue: profile.ignoredDirectoryPatterns == ServerProfile.defaultSynologyIgnoredPatterns
            )
        } else if applySynologyPresetOnAppear {
            let preset = ServerProfile.synologyDS223Preset(
                protocolType: .webdav,
                primaryLANHost: ""
            )
            _name = State(initialValue: preset.name)
            _protocolType = State(initialValue: preset.protocolType)
            _primaryHost = State(initialValue: "")
            _fallbackHost = State(initialValue: "")
            _port = State(initialValue: preset.port)
            _useTLS = State(initialValue: preset.useTLS)
            _pinSelfSignedTLS = State(initialValue: preset.pinSelfSignedTLS)
            _basePath = State(initialValue: preset.basePath)
            _username = State(initialValue: "")
            _password = State(initialValue: "")
            _isEnabled = State(initialValue: true)
            _isSynologyPresetActive = State(initialValue: true)
        } else {
            _name = State(initialValue: "")
            _protocolType = State(initialValue: .webdav)
            _primaryHost = State(initialValue: "")
            _fallbackHost = State(initialValue: "")
            _port = State(initialValue: ServerProtocol.webdav.defaultPort(useTLS: true))
            _useTLS = State(initialValue: true)
            _pinSelfSignedTLS = State(initialValue: false)
            _basePath = State(initialValue: "/music")
            _username = State(initialValue: "")
            _password = State(initialValue: "")
            _isEnabled = State(initialValue: true)
            _isSynologyPresetActive = State(initialValue: false)
        }
    }

    private var hasQuickConnectError: Bool {
        ServerProfile.isQuickConnectHost(primaryHost) || ServerProfile.isQuickConnectHost(fallbackHost)
    }

    private var hasFTPGuestError: Bool {
        guard protocolType == .ftp && isSynologyPresetActive else { return false }
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty || trimmed == "guest"
    }

    private var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !primaryHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !hasQuickConnectError
            && !hasFTPGuestError
            && !isSaving
    }

    private var canTestConnection: Bool {
        !primaryHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !hasQuickConnectError
            && !hasFTPGuestError
            && !testState.isRunning
    }

    public var body: some View {
        Form {
            synologyPresetSection

            if hasQuickConnectError {
                quickConnectBanner
            }

            if let saveError {
                Section {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            connectionSection
            endpointsSection
            securitySection
            credentialsSection
            diagnosticsSection
        }
        .navigationTitle(existingProfile == nil ? "Add Server" : "Edit Server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task { await saveProfile() }
                }
                .disabled(!canSubmit)
            }
        }
    }

    // MARK: - Sections

    private var synologyPresetSection: some View {
        Section {
            Button {
                applySynologyDSM7Preset()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Synology NAS (DSM 7)")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("One-tap preset: WebDAV 5006 • SMB 445 • FTP 21, 15s HDD wake tolerance & @eaDir exclusions")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if isSynologyPresetActive {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("Quick Preset")
        }
    }

    private var quickConnectBanner: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 4) {
                    Text("QuickConnect URLs Are Not Supported")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                    Text("Synology DSM does not expose WebDAV, SMB, or FTP over quickconnect.to. Enter your NAS LAN IP (e.g. 192.168.1.100) for Primary and a DDNS or VPN (Tailscale/WireGuard) hostname for Fallback.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var connectionSection: some View {
        Section("Server & Protocol") {
            TextField("Server Name (e.g. Synology DS223)", text: $name)

            Picker("Protocol", selection: $protocolType) {
                Text("WebDAV").tag(ServerProtocol.webdav)
                Text("SMB (SMB2/3)").tag(ServerProtocol.smb)
                Text("FTP / FTPS").tag(ServerProtocol.ftp)
            }
            .onChange(of: protocolType) { _, newProtocol in
                applyDefaultPortAndTLS(for: newProtocol)
                testState = .idle
            }

            HStack {
                Text("Port")
                Spacer()
                TextField("Port", value: $port, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
            }

            TextField("Base Path (e.g. /music)", text: $basePath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
    }

    private var endpointsSection: some View {
        Section {
            TextField("Primary (LAN IP, e.g. 192.168.1.100)", text: $primaryHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            TextField("Fallback (DDNS / VPN, optional)", text: $fallbackHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        } header: {
            Text("Dual Endpoints")
        } footer: {
            Text("Primary (LAN IP) is tried first on Wi-Fi to avoid router NAT Loopback failures. Fallback (DDNS / VPN) is used automatically when away from home.")
        }
    }

    @ViewBuilder
    private var securitySection: some View {
        if protocolType != .smb {
            Section {
                Toggle("Use TLS (HTTPS / FTPS)", isOn: $useTLS)
                    .onChange(of: useTLS) { _, newValue in
                        if protocolType == .webdav {
                            port = ServerProtocol.webdav.defaultPort(useTLS: newValue)
                        }
                        if !newValue {
                            pinSelfSignedTLS = false
                        }
                        testState = .idle
                    }

                if useTLS {
                    Toggle("Pin Self-Signed Certificate (SHA-256)", isOn: $pinSelfSignedTLS)
                }
            } header: {
                Text("TLS & Certificate Pinning")
            } footer: {
                Text("Enable per-host SHA-256 pinning if your Synology NAS uses a self-signed certificate on port 5006.")
            }
        }
    }

    private var credentialsSection: some View {
        Section {
            TextField("Username", text: $username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            SecureField("Password", text: $password)

            if hasFTPGuestError {
                Label(
                    "Synology FTP requires a non-empty DSM username (guest login is disallowed).",
                    systemImage: "exclamationmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        } header: {
            Text("Credentials (Stored in Keychain)")
        } footer: {
            if protocolType == .ftp {
                Text("DSM FTP uses passive mode (port 21 + data range 55536–55567) and caps connections at 2 per server.")
            }
        }
    }

    private var diagnosticsSection: some View {
        Section("Connection Diagnostics") {
            Button {
                Task { await runConnectionTest() }
            } label: {
                HStack {
                    if testState.isRunning {
                        ProgressView()
                            .padding(.trailing, 4)
                    } else {
                        Image(systemName: "network")
                    }
                    Text(testState.isRunning ? "Testing..." : "Test Connection")
                }
            }
            .disabled(!canTestConnection)

            switch testState {
            case .idle:
                EmptyView()
            case .connecting(let endpoint):
                Label("Connecting to \(endpoint)...", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .wakingNAS(let endpoint):
                VStack(alignment: .leading, spacing: 4) {
                    Label("Waking NAS...", systemImage: "powersleep")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.orange)
                    Text("Waiting for \(endpoint) drives to spin up from hibernation (up to 15s).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            case .succeeded(let diagnostics):
                VStack(alignment: .leading, spacing: 4) {
                    Label(diagnostics.detailMessage, systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.green)
                    if diagnostics.wokeFromHibernation {
                        Text("NAS spun up from hibernation during probe.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            case .failed(let message):
                Label(message, systemImage: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Actions

    private func applySynologyDSM7Preset() {
        let preset = ServerProfile.synologyDS223Preset(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Synology DS223" : name,
            protocolType: protocolType,
            primaryLANHost: primaryHost,
            fallbackDDNSHost: fallbackHost.isEmpty ? nil : fallbackHost,
            useTLS: protocolType == .smb ? false : true,
            pinSelfSignedTLS: protocolType != .smb,
            basePath: basePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || basePath == "/"
                ? "/music"
                : basePath,
            username: username.isEmpty ? nil : username
        )

        name = preset.name
        port = preset.port
        useTLS = preset.useTLS
        pinSelfSignedTLS = preset.pinSelfSignedTLS
        basePath = preset.basePath
        isSynologyPresetActive = true
        testState = .idle
    }

    private func applyDefaultPortAndTLS(for newProtocol: ServerProtocol) {
        switch newProtocol {
        case .webdav:
            if isSynologyPresetActive {
                useTLS = true
                pinSelfSignedTLS = true
            }
            port = ServerProtocol.webdav.defaultPort(useTLS: useTLS)
        case .smb:
            useTLS = false
            pinSelfSignedTLS = false
            port = ServerProtocol.smb.defaultPort(useTLS: false)
        case .ftp:
            if isSynologyPresetActive {
                useTLS = true
            }
            port = ServerProtocol.ftp.defaultPort(useTLS: useTLS)
        }
    }

    private func buildProfile() -> ServerProfile {
        let trimmedFallback = fallbackHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPath = basePath.trimmingCharacters(in: .whitespacesAndNewlines)

        return ServerProfile(
            id: existingProfile?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            protocolType: protocolType,
            primaryHost: primaryHost.trimmingCharacters(in: .whitespacesAndNewlines),
            fallbackHost: trimmedFallback.isEmpty ? nil : trimmedFallback,
            port: port,
            useTLS: protocolType == .smb ? false : useTLS,
            pinSelfSignedTLS: protocolType == .smb ? false : (useTLS && pinSelfSignedTLS),
            basePath: trimmedPath.isEmpty ? "/" : trimmedPath,
            username: trimmedUser.isEmpty ? nil : trimmedUser,
            connectionTimeoutSeconds: 15.0,
            maxConcurrentConnections: protocolType.defaultMaxConcurrentConnections,
            ignoredDirectoryPatterns: isSynologyPresetActive
                ? ServerProfile.defaultSynologyIgnoredPatterns
                : (existingProfile?.ignoredDirectoryPatterns ?? ServerProfile.defaultSynologyIgnoredPatterns),
            isEnabled: isEnabled,
            createdAt: existingProfile?.createdAt ?? Date(),
            updatedAt: Date()
        )
    }

    private func runConnectionTest() async {
        let profile = buildProfile()
        testState = .connecting(endpoint: "\(profile.primaryHost):\(profile.port)")
        let finalState = await onTestConnection(profile, password) { state in
            Task { @MainActor in
                testState = state
            }
        }
        testState = finalState
    }

    private func saveProfile() async {
        isSaving = true
        saveError = nil
        defer { isSaving = false }

        do {
            let profile = buildProfile()
            try await onSave(profile, password)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

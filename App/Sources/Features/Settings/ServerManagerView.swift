import Core
import Foundation
import GRDB
import Network
import Observation
import SwiftUI

/// Live state emitted during a server connection diagnostic test.
public enum ConnectionTestState: Sendable, Equatable {
    case idle
    case connecting(endpoint: String)
    case wakingNAS(endpoint: String)
    case succeeded(ConnectionDiagnostics)
    case failed(String)

    public var isRunning: Bool {
        switch self {
        case .connecting, .wakingNAS:
            return true
        case .idle, .succeeded, .failed:
            return false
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

/// Async closure used to test connectivity for a `ServerProfile`, emitting progress states such as `.wakingNAS`.
public typealias ServerConnectionTester = @Sendable (
    ServerProfile,
    ServerCredentials?,
    @escaping @Sendable (ConnectionTestState) -> Void
) async -> ConnectionTestState

/// Default TCP/TLS reachability tester implementing Synology DS223 dual-endpoint fallback
/// and >= 15s HDD hibernation spin-up tolerance.
public enum DefaultServerConnectionTester {
    public static let tester: ServerConnectionTester = { profile, credentials, onProgress in
        if profile.usesQuickConnectHost {
            let state = ConnectionTestState.failed(
                "QuickConnect URLs (quickconnect.to) are not supported for WebDAV, SMB, or FTP. Use a LAN IP, .local hostname, DDNS, or VPN."
            )
            onProgress(state)
            return state
        }

        let primary = profile.primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !primary.isEmpty else {
            let state = ConnectionTestState.failed("Primary (LAN IP) host is required.")
            onProgress(state)
            return state
        }

        if profile.protocolType == .ftp {
            let user = (credentials?.username ?? profile.username ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if user.isEmpty || user == "guest" {
                let state = ConnectionTestState.failed(
                    "Synology FTP requires a valid DSM user account; empty or guest logins are not allowed."
                )
                onProgress(state)
                return state
            }
        }

        let fallback = profile.fallbackHost?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasFallback = fallback.map { !$0.isEmpty } ?? false

        // 1. Short 2s probe on Primary LAN host first to avoid NAT loopback stalls.
        onProgress(.connecting(endpoint: "\(primary):\(profile.port)"))
        let primaryProbeTimeout: TimeInterval = hasFallback ? 2.0 : max(15.0, profile.connectionTimeoutSeconds)
        if let result = await probeEndpoint(
            host: primary,
            port: profile.port,
            timeout: primaryProbeTimeout,
            usedFallback: false,
            onProgress: onProgress
        ) {
            onProgress(result)
            return result
        }

        // 2. Automatic fallback to DDNS / VPN host with full >= 15s HDD hibernation tolerance.
        if let fallback, !fallback.isEmpty {
            onProgress(.connecting(endpoint: "\(fallback):\(profile.port)"))
            let fallbackTimeout = max(15.0, profile.connectionTimeoutSeconds)
            if let result = await probeEndpoint(
                host: fallback,
                port: profile.port,
                timeout: fallbackTimeout,
                usedFallback: true,
                onProgress: onProgress
            ) {
                onProgress(result)
                return result
            }
        }

        let failure = ConnectionTestState.failed(
            "Unable to reach \(primary)\(hasFallback ? " or fallback host" : "") on port \(profile.port)."
        )
        onProgress(failure)
        return failure
    }

    private static func probeEndpoint(
        host: String,
        port: Int,
        timeout: TimeInterval,
        usedFallback: Bool,
        onProgress: @escaping @Sendable (ConnectionTestState) -> Void
    ) async -> ConnectionTestState? {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return .failed("Invalid port number: \(port)")
        }

        let endpointLabel = "\(host):\(port)"
        let start = ContinuousClock.now

        let wakeTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                onProgress(.wakingNAS(endpoint: endpointLabel))
            }
        }

        let outcome = await tcpConnect(host: host, port: nwPort, timeout: timeout)
        wakeTask.cancel()

        let elapsed = start.duration(to: ContinuousClock.now)
        let latencyMs = Int(elapsed.components.seconds * 1000)
            + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)

        switch outcome {
        case .connected:
            let woke = latencyMs >= 1500
            let diagnostics = ConnectionDiagnostics(
                resolvedHost: host,
                usedFallback: usedFallback,
                latencyMs: max(1, latencyMs),
                wokeFromHibernation: woke,
                detailMessage: usedFallback
                    ? "Connected via Fallback (DDNS/VPN) in \(max(1, latencyMs)) ms."
                    : "Connected via Primary (LAN) in \(max(1, latencyMs)) ms."
            )
            return .succeeded(diagnostics)
        case .failed:
            return nil
        }
    }

    private enum TCPProbeOutcome: Sendable {
        case connected
        case failed
    }

    private static func tcpConnect(
        host: String,
        port: NWEndpoint.Port,
        timeout: TimeInterval
    ) async -> TCPProbeOutcome {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(
                host: NWEndpoint.Host(host),
                port: port,
                using: .tcp
            )
            let gate = ContinuationGate()

            let timeoutWork = DispatchWorkItem {
                if gate.tryComplete() {
                    connection.cancel()
                    continuation.resume(returning: .failed)
                }
            }
            let queue = DispatchQueue(label: "com.symfonium.ios.server-probe")
            queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.tryComplete() {
                        timeoutWork.cancel()
                        connection.cancel()
                        continuation.resume(returning: .connected)
                    }
                case .failed, .cancelled:
                    if gate.tryComplete() {
                        timeoutWork.cancel()
                        continuation.resume(returning: .failed)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }
}

private final class ContinuationGate: @unchecked Sendable {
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

/// View model managing `ServerProfile` persistence in `AppDatabase` and secrets in `KeychainStore`.
@MainActor
@Observable
public final class ServerManagerViewModel {
    public private(set) var servers: [ServerProfile] = []
    public private(set) var isLoading = false
    public var errorMessage: String?

    private let database: AppDatabase
    private let keychain: KeychainStore
    private let connectionTester: ServerConnectionTester

    public init(
        database: AppDatabase,
        keychain: KeychainStore = KeychainStore(),
        connectionTester: @escaping ServerConnectionTester = DefaultServerConnectionTester.tester
    ) {
        self.database = database
        self.keychain = keychain
        self.connectionTester = connectionTester
    }

    /// Loads all configured server profiles ordered by creation date.
    public func loadServers() async {
        isLoading = true
        defer { isLoading = false }

        do {
            let loaded = try await database.dbWriter.read { db in
                try ServerProfile
                    .order(Column("created_at").asc)
                    .fetchAll(db)
            }
            servers = loaded
            errorMessage = nil
        } catch {
            errorMessage = "Failed to load servers: \(error.localizedDescription)"
        }
    }

    /// Persists a new or edited `ServerProfile` to `AppDatabase` and its credentials to `KeychainStore`.
    public func saveServer(_ profile: ServerProfile, password: String) async throws {
        var sanitized = profile
        sanitized.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.primaryHost = profile.primaryHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFallback = profile.fallbackHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.fallbackHost = (trimmedFallback?.isEmpty == true) ? nil : trimmedFallback
        let trimmedUser = profile.username?.trimmingCharacters(in: .whitespacesAndNewlines)
        sanitized.username = (trimmedUser?.isEmpty == true) ? nil : trimmedUser
        sanitized.updatedAt = Date()

        guard !sanitized.name.isEmpty else {
            throw ServerValidationError.emptyName
        }
        guard !sanitized.primaryHost.isEmpty else {
            throw ServerValidationError.emptyPrimaryHost
        }
        guard !sanitized.usesQuickConnectHost else {
            throw ServerValidationError.quickConnectNotSupported
        }

        try await database.dbWriter.write { [sanitized] db in
            try sanitized.save(db)
        }

        let effectiveUsername = sanitized.username ?? ""
        if effectiveUsername.isEmpty && password.isEmpty {
            try keychain.deleteCredentials(forServerID: sanitized.id)
        } else {
            try keychain.saveCredentials(
                ServerCredentials(username: effectiveUsername, password: password),
                forServerID: sanitized.id
            )
        }

        await loadServers()
    }

    /// Deletes a `ServerProfile` from `AppDatabase` and removes its credentials from `KeychainStore`.
    public func deleteServer(_ profile: ServerProfile) async {
        do {
            _ = try await database.dbWriter.write { db in
                try profile.delete(db)
            }
            try keychain.deleteCredentials(forServerID: profile.id)
            await loadServers()
        } catch {
            errorMessage = "Failed to delete server: \(error.localizedDescription)"
        }
    }

    /// Toggles `isEnabled` for a server profile and persists the change.
    public func toggleEnabled(_ profile: ServerProfile) async {
        var updated = profile
        updated.isEnabled.toggle()
        updated.updatedAt = Date()

        do {
            try await database.dbWriter.write { [updated] db in
                try updated.save(db)
            }
            await loadServers()
        } catch {
            errorMessage = "Failed to update server status: \(error.localizedDescription)"
        }
    }

    /// Loads the stored password for `serverID` from `KeychainStore` (never from SQLite).
    public func loadPassword(for serverID: UUID) -> String {
        (try? keychain.loadCredentials(forServerID: serverID)?.password) ?? ""
    }

    /// Runs connection diagnostics for `profile` using `connectionTester`.
    public func testConnection(
        for profile: ServerProfile,
        password: String,
        onStateChange: @escaping @Sendable (ConnectionTestState) -> Void
    ) async -> ConnectionTestState {
        let credentials: ServerCredentials?
        let trimmedUser = profile.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedUser.isEmpty && password.isEmpty {
            credentials = nil
        } else {
            credentials = ServerCredentials(username: trimmedUser, password: password)
        }
        return await connectionTester(profile, credentials, onStateChange)
    }
}

public enum ServerValidationError: LocalizedError, Sendable, Equatable {
    case emptyName
    case emptyPrimaryHost
    case quickConnectNotSupported

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Please enter a server name."
        case .emptyPrimaryHost:
            return "Please enter a Primary (LAN IP) host."
        case .quickConnectNotSupported:
            return "quickconnect.to is not supported for WebDAV, SMB, or FTP."
        }
    }
}

/// SwiftUI list view for managing configured NAS and remote file servers.
public struct ServerManagerView: View {
    @State private var viewModel: ServerManagerViewModel
    @State private var editingTarget: EditingTarget?

    private enum EditingTarget: Identifiable {
        case create(applySynologyPreset: Bool)
        case edit(ServerProfile)

        var id: String {
            switch self {
            case .create(let preset):
                return "create-\(preset)"
            case .edit(let profile):
                return profile.id.uuidString
            }
        }
    }

    public init(viewModel: ServerManagerViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    public var body: some View {
        List {
            if let errorMessage = viewModel.errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            if viewModel.servers.isEmpty && !viewModel.isLoading {
                Section {
                    ContentUnavailableView {
                        Label("No Servers Configured", systemImage: "externaldrive.connected.to.line.below")
                    } description: {
                        Text("Add your Synology NAS or remote music server via WebDAV, SMB, or FTP.")
                    } actions: {
                        Button("Add Synology NAS (DSM 7)") {
                            editingTarget = .create(applySynologyPreset: true)
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Add Custom Server") {
                            editingTarget = .create(applySynologyPreset: false)
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
            } else {
                Section {
                    ForEach(viewModel.servers) { server in
                        ServerRowView(
                            server: server,
                            onEdit: { editingTarget = .edit(server) },
                            onToggleEnabled: {
                                Task { await viewModel.toggleEnabled(server) }
                            }
                        )
                    }
                    .onDelete { offsets in
                        let targets = offsets.map { viewModel.servers[$0] }
                        Task {
                            for server in targets {
                                await viewModel.deleteServer(server)
                            }
                        }
                    }
                } header: {
                    Text("Configured Servers")
                } footer: {
                    Text("Passwords are stored securely in the iOS Keychain (ThisDeviceOnly) and never written to the local database.")
                }
            }
        }
        .navigationTitle("Servers")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        editingTarget = .create(applySynologyPreset: true)
                    } label: {
                        Label("Synology NAS (DSM 7)", systemImage: "server.rack")
                    }

                    Button {
                        editingTarget = .create(applySynologyPreset: false)
                    } label: {
                        Label("Custom Server", systemImage: "plus")
                    }
                } label: {
                    Label("Add Server", systemImage: "plus")
                }
            }
        }
        .task {
            await viewModel.loadServers()
        }
        .sheet(item: $editingTarget) { target in
            NavigationStack {
                switch target {
                case .create(let applyPreset):
                    ServerEditView(
                        existingProfile: nil,
                        initialPassword: "",
                        applySynologyPresetOnAppear: applyPreset,
                        onSave: { profile, password in
                            try await viewModel.saveServer(profile, password: password)
                        },
                        onTestConnection: { profile, password, onProgress in
                            await viewModel.testConnection(
                                for: profile,
                                password: password,
                                onStateChange: onProgress
                            )
                        }
                    )
                case .edit(let profile):
                    ServerEditView(
                        existingProfile: profile,
                        initialPassword: viewModel.loadPassword(for: profile.id),
                        applySynologyPresetOnAppear: false,
                        onSave: { updated, password in
                            try await viewModel.saveServer(updated, password: password)
                        },
                        onTestConnection: { updated, password, onProgress in
                            await viewModel.testConnection(
                                for: updated,
                                password: password,
                                onStateChange: onProgress
                            )
                        }
                    )
                }
            }
        }
    }
}

private struct ServerRowView: View {
    let server: ServerProfile
    let onEdit: () -> Void
    let onToggleEnabled: () -> Void

    var body: some View {
        Button(action: onEdit) {
            HStack(spacing: 12) {
                Image(systemName: iconName)
                    .font(.title3)
                    .foregroundStyle(server.isEnabled ? Color.accentColor : Color.secondary)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(server.name)
                            .font(.headline)
                            .foregroundStyle(.primary)

                        Text(protocolLabel)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())

                        if server.pinSelfSignedTLS && server.useTLS {
                            Image(systemName: "lock.shield.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .accessibilityLabel("Self-signed TLS pinned")
                        }
                    }

                    Text("\(server.primaryHost):\(server.port)\(server.basePath)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let fallback = server.fallbackHost, !fallback.isEmpty {
                        Text("Fallback: \(fallback)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Toggle(
                    "Enabled",
                    isOn: Binding(
                        get: { server.isEnabled },
                        set: { _ in onToggleEnabled() }
                    )
                )
                .labelsHidden()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var iconName: String {
        switch server.protocolType {
        case .webdav:
            return "globe"
        case .smb:
            return "externaldrive.connected.to.line.below"
        case .ftp:
            return "folder.badge.gearshape"
        }
    }

    private var protocolLabel: String {
        switch server.protocolType {
        case .webdav:
            return server.useTLS ? "WebDAV HTTPS" : "WebDAV"
        case .smb:
            return "SMB"
        case .ftp:
            return server.useTLS ? "FTPS" : "FTP"
        }
    }
}

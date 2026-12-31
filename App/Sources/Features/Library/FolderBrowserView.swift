import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import Observation
import RemoteProviders
import SwiftUI

/// ViewModel for `FolderBrowserView`, browsing live remote directories via `AppEnvironment`
/// (with Keychain credentials + per-host TLS pinning) and filtering Synology/macOS system entries.
@MainActor
@Observable
public final class FolderBrowserViewModel {
    public private(set) var servers: [ServerProfile] = []
    public var selectedServerID: UUID?
    public private(set) var currentPath: String = "/"
    public private(set) var entries: [RemoteFileEntry] = []
    public private(set) var isLoading: Bool = false
    public private(set) var isWakingNAS: Bool = false
    public private(set) var errorMessage: String?

    private let database: AppDatabase
    private weak var environment: AppEnvironment?
    private let providerFactory: (@Sendable (ServerProfile, RemoteConnectionStateHandler?) -> any RemoteMediaProvider)?

    public init(
        database: AppDatabase,
        environment: AppEnvironment? = nil,
        providerFactory: (@Sendable (ServerProfile, RemoteConnectionStateHandler?) -> any RemoteMediaProvider)? = nil
    ) {
        self.database = database
        self.environment = environment
        self.providerFactory = providerFactory
    }

    public func attach(environment: AppEnvironment) {
        self.environment = environment
    }

    public var selectedServer: ServerProfile? {
        servers.first(where: { $0.id == selectedServerID }) ?? servers.first
    }

    public var pathComponents: [String] {
        currentPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    public func loadServersAndRoot() async {
        do {
            let loaded = try await Self.fetchEnabledServers(database: database)
            servers = loaded
            if selectedServerID == nil || !loaded.contains(where: { $0.id == selectedServerID }) {
                selectedServerID = loaded.first?.id
            }
            if let server = selectedServer {
                currentPath = RemotePathUtilities.normalizePath(server.basePath)
                await loadDirectory(path: currentPath)
            } else {
                entries = []
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func selectServer(_ server: ServerProfile) async {
        selectedServerID = server.id
        currentPath = RemotePathUtilities.normalizePath(server.basePath)
        await loadDirectory(path: currentPath)
    }

    public func navigateTo(path: String) async {
        let normalized = RemotePathUtilities.normalizePath(path)
        currentPath = normalized
        await loadDirectory(path: normalized)
    }

    public func navigateUp() async {
        let components = pathComponents
        guard !components.isEmpty else { return }
        let parent = "/" + components.dropLast().joined(separator: "/")
        await navigateTo(path: parent)
    }

    public func loadDirectory(path: String) async {
        guard let server = selectedServer else {
            entries = []
            return
        }

        isLoading = true
        isWakingNAS = false
        errorMessage = nil

        let filter = SynologyExclusionFilter(excludedPatterns: server.ignoredDirectoryPatterns)

        do {
            let rawEntries: [RemoteFileEntry]
            if let environment {
                if case .wakingNAS = environment.connectionStates[server.id] {
                    isWakingNAS = true
                }
                rawEntries = try await environment.listRemoteDirectory(
                    for: server,
                    credentials: nil,
                    path: path
                )
            } else {
                let factory = providerFactory ?? Self.defaultProviderFactory
                let provider = factory(server) { [weak self] state in
                    Task { @MainActor [weak self] in
                        if case .wakingNAS = state {
                            self?.isWakingNAS = true
                        } else if case .connected = state {
                            self?.isWakingNAS = false
                        }
                    }
                }
                rawEntries = try await provider.listDirectory(path: path)
            }

            let filtered = filter.filterBrowseEntries(rawEntries)
            entries = filtered.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        } catch {
            errorMessage = error.localizedDescription
            entries = []
        }

        isWakingNAS = false
        isLoading = false
    }

    public func resolveTrack(for entry: RemoteFileEntry, server: ServerProfile) async -> Track {
        let serverID = server.id.uuidString
        let normalizedPath = RemotePathUtilities.normalizePath(entry.path)
        if let existing = try? await database.dbWriter.read({ db in
            try Track.fetchOne(
                db,
                sql: "SELECT * FROM tracks WHERE server_id = ? AND file_path = ?",
                arguments: [serverID, normalizedPath]
            )
        }) {
            return existing
        }

        let ext = (entry.name as NSString).pathExtension.uppercased()
        let baseName = (entry.name as NSString).deletingPathExtension
        return Track(
            serverID: server.id,
            title: baseName.isEmpty ? entry.name : baseName,
            artistName: server.name,
            filePath: normalizedPath,
            fileSize: entry.size ?? 0,
            remoteETag: entry.etag,
            modifiedAt: entry.modifiedAt,
            audioFormat: ext.isEmpty ? "AUDIO" : ext
        )
    }

    // MARK: - Helpers

    nonisolated private static func fetchEnabledServers(database: AppDatabase) async throws -> [ServerProfile] {
        try await database.dbWriter.read { db in
            try ServerProfile.fetchAll(
                db,
                sql: "SELECT * FROM server_profiles WHERE is_enabled = 1 ORDER BY name COLLATE NOCASE ASC"
            )
        }
    }

    nonisolated private static let defaultProviderFactory: @Sendable (
        ServerProfile,
        RemoteConnectionStateHandler?
    ) -> any RemoteMediaProvider = { profile, onStateChange in
        switch profile.protocolType {
        case .webdav:
            return WebDAVProvider(profile: profile, onStateChange: onStateChange)
        case .smb:
            return SMBProvider(profile: profile, onStateChange: onStateChange)
        case .ftp:
            return FTPProvider(profile: profile, onStateChange: onStateChange)
        }
    }
}

/// Live remote folder browser using `AppEnvironment` (Keychain + self-signed TLS pinning)
/// and `SynologyExclusionFilter`.
public struct FolderBrowserView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var viewModel: FolderBrowserViewModel?
    private let legacyDatabase: AppDatabase?
    private let filter = SynologyExclusionFilter()

    public init() {
        self.legacyDatabase = nil
    }

    /// Legacy convenience initializer kept for source compatibility.
    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine
    ) {
        self.legacyDatabase = database
        self._viewModel = State(initialValue: FolderBrowserViewModel(database: database))
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let vm = viewModel {
                if vm.servers.count > 1 {
                    serverPickerBar(vm)
                }

                if vm.selectedServer != nil {
                    breadcrumbBar(vm)
                    Divider()
                }

                if vm.isWakingNAS || isSelectedServerWaking(vm) {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("喚醒 NAS 中…")
                            .font(.subheadline.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(OlienPalette.quickActionFill.opacity(0.6))
                }

                directoryContent(vm)
            } else {
                ProgressView("載入媒體源中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(OlienPalette.background.ignoresSafeArea())
        .navigationTitle("資料夾瀏覽")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let vm = viewModel, vm.currentPath != "/" {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await vm.navigateUp() }
                    } label: {
                        Label("上一層", systemImage: "chevron.left")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    guard let vm = viewModel else { return }
                    Task { await vm.loadDirectory(path: vm.currentPath) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("重新整理資料夾")
            }
        }
        .task {
            if viewModel == nil {
                let db = legacyDatabase ?? env.database
                let vm = FolderBrowserViewModel(database: db, environment: env)
                viewModel = vm
                await vm.loadServersAndRoot()
            } else if let vm = viewModel {
                vm.attach(environment: env)
                if vm.servers.isEmpty {
                    await vm.loadServersAndRoot()
                }
            }
        }
    }

    private func isSelectedServerWaking(_ vm: FolderBrowserViewModel) -> Bool {
        guard let serverID = vm.selectedServer?.id else { return false }
        if case .wakingNAS = env.connectionStates[serverID] {
            return true
        }
        return false
    }

    private func serverPickerBar(_ vm: FolderBrowserViewModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(vm.servers) { server in
                    let isSelected = server.id == vm.selectedServer?.id
                    Button {
                        Task { await vm.selectServer(server) }
                    } label: {
                        Label(server.name, systemImage: "externaldrive.connected.to.line.below")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(isSelected ? OlienPalette.quickActionForeground : .primary)
                            .background(
                                isSelected ? OlienPalette.quickActionFill : OlienPalette.surface,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func breadcrumbBar(_ vm: FolderBrowserViewModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    Task { await vm.navigateTo(path: "/") }
                } label: {
                    Image(systemName: "internaldrive")
                        .font(.subheadline)
                }
                .buttonStyle(.plain)

                let components = vm.pathComponents
                ForEach(Array(components.enumerated()), id: \.offset) { index, component in
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    let targetPath = "/" + components.prefix(index + 1).joined(separator: "/")
                    Button(component) {
                        Task { await vm.navigateTo(path: targetPath) }
                    }
                    .font(.subheadline.weight(index == components.count - 1 ? .semibold : .regular))
                    .foregroundStyle(index == components.count - 1 ? .primary : .secondary)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func directoryContent(_ vm: FolderBrowserViewModel) -> some View {
        if vm.selectedServer == nil {
            LibraryEmptyStateView(
                systemImage: "server.rack",
                title: "尚未設定媒體源",
                message: "請前往設定新增 Synology NAS（WebDAV、SMB 或 FTP）後即可瀏覽資料夾。"
            )
        } else if vm.isLoading && vm.entries.isEmpty {
            ProgressView(vm.isWakingNAS ? "喚醒 NAS 中…" : "載入資料夾中…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage = vm.errorMessage, vm.entries.isEmpty {
            LibraryEmptyStateView(
                systemImage: "exclamationmark.triangle",
                title: "無法讀取資料夾",
                message: errorMessage,
                buttonTitle: "重試",
                action: {
                    Task { await vm.loadDirectory(path: vm.currentPath) }
                }
            )
        } else if vm.entries.isEmpty {
            LibraryEmptyStateView(
                systemImage: "folder",
                title: "資料夾是空的",
                message: "此目錄目前沒有可顯示的音訊檔案或子資料夾。"
            )
        } else {
            List(vm.entries) { entry in
                entryRow(entry, vm: vm)
                    .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, 118, for: .scrollContent)
            .refreshable {
                await vm.loadDirectory(path: vm.currentPath)
            }
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: RemoteFileEntry, vm: FolderBrowserViewModel) -> some View {
        if entry.isDirectory {
            Button {
                Task { await vm.navigateTo(path: entry.path) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .font(.title3)
                        .foregroundStyle(OlienPalette.primaryAccent)
                    Text(entry.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            let isAudio = filter.isSupportedAudioFile(name: entry.name)
            Button {
                guard isAudio, let server = vm.selectedServer else { return }
                Task {
                    let track = await vm.resolveTrack(for: entry, server: server)
                    await env.play(tracks: [track], startIndex: 0)
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isAudio ? "music.note" : "doc")
                        .font(.title3)
                        .foregroundStyle(isAudio ? .primary : .secondary)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.body)
                            .foregroundStyle(isAudio ? .primary : .secondary)
                            .lineLimit(1)

                        if let size = entry.size {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if isAudio {
                        let ext = (entry.name as NSString).pathExtension.uppercased()
                        if !ext.isEmpty {
                            Text(ext)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(OlienPalette.surface, in: Capsule())
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isAudio)
        }
    }
}

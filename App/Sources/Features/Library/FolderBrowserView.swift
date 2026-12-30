import AudioEngine
import Core
import Foundation
import GRDB
import Indexer
import Observation
import RemoteProviders
import SwiftUI

/// ViewModel for `FolderBrowserView`, browsing live remote directories via `RemoteMediaProvider`
/// and filtering Synology/macOS system entries with `SynologyExclusionFilter`.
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
    private let providerFactory: @Sendable (ServerProfile, RemoteConnectionStateHandler?) -> any RemoteMediaProvider

    public init(
        database: AppDatabase,
        providerFactory: (@Sendable (ServerProfile, RemoteConnectionStateHandler?) -> any RemoteMediaProvider)? = nil
    ) {
        self.database = database
        self.providerFactory = providerFactory ?? Self.defaultProviderFactory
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
        let provider = providerFactory(server) { [weak self] state in
            Task { @MainActor [weak self] in
                if case .wakingNAS = state {
                    self?.isWakingNAS = true
                } else if case .connected = state {
                    self?.isWakingNAS = false
                }
            }
        }

        do {
            let rawEntries = try await provider.listDirectory(path: path)
            // Explicitly filter out @eaDir, #recycle, @SynoResource, @tmp, .DS_Store, ._*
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

/// Live remote folder browser using `RemoteMediaProvider` and `SynologyExclusionFilter`.
public struct FolderBrowserView: View {
    @State private var viewModel: FolderBrowserViewModel

    private let database: AppDatabase
    private let playerEngine: AudioPlayerEngine
    private let filter = SynologyExclusionFilter()

    public init(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self._viewModel = State(initialValue: FolderBrowserViewModel(database: database))
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if viewModel.servers.count > 1 {
                    serverPickerBar
                }

                if viewModel.selectedServer != nil {
                    breadcrumbBar
                    Divider()
                }

                if viewModel.isWakingNAS {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Waking NAS...")
                            .font(.subheadline.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.14))
                }

                directoryContent
            }
            .navigationTitle("Folders")
            .toolbar {
                if viewModel.currentPath != "/" {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            Task { await viewModel.navigateUp() }
                        } label: {
                            Label("Up", systemImage: "chevron.left")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await viewModel.loadDirectory(path: viewModel.currentPath) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh folder")
                }
            }
            .task {
                if viewModel.servers.isEmpty {
                    await viewModel.loadServersAndRoot()
                }
            }
        }
    }

    private var serverPickerBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.servers) { server in
                    let isSelected = server.id == viewModel.selectedServer?.id
                    Button {
                        Task { await viewModel.selectServer(server) }
                    } label: {
                        Label(server.name, systemImage: "externaldrive.connected.to.line.below")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(isSelected ? Color(.systemBackground) : .primary)
                            .background(
                                isSelected ? Color.accentColor : Color(.secondarySystemFill),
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

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    Task { await viewModel.navigateTo(path: "/") }
                } label: {
                    Image(systemName: "internaldrive")
                        .font(.subheadline)
                }
                .buttonStyle(.plain)

                let components = viewModel.pathComponents
                ForEach(Array(components.enumerated()), id: \.offset) { index, component in
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    let targetPath = "/" + components.prefix(index + 1).joined(separator: "/")
                    Button(component) {
                        Task { await viewModel.navigateTo(path: targetPath) }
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
    private var directoryContent: some View {
        if viewModel.selectedServer == nil {
            ContentUnavailableView(
                "No Remote Servers",
                systemImage: "server.rack",
                description: Text("Add a Synology NAS (WebDAV, SMB, or FTP) in Settings to browse folders.")
            )
        } else if viewModel.isLoading && viewModel.entries.isEmpty {
            ProgressView(viewModel.isWakingNAS ? "Waking NAS..." : "Loading folder...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage = viewModel.errorMessage, viewModel.entries.isEmpty {
            ContentUnavailableView(
                "Folder Unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text(errorMessage)
            )
        } else if viewModel.entries.isEmpty {
            ContentUnavailableView("Empty Folder", systemImage: "folder")
        } else {
            List(viewModel.entries) { entry in
                entryRow(entry)
            }
            .listStyle(.plain)
            .contentMargins(.bottom, 84, for: .scrollContent)
            .refreshable {
                await viewModel.loadDirectory(path: viewModel.currentPath)
            }
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: RemoteFileEntry) -> some View {
        if entry.isDirectory {
            Button {
                Task { await viewModel.navigateTo(path: entry.path) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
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
                guard isAudio, let server = viewModel.selectedServer else { return }
                Task {
                    let track = await viewModel.resolveTrack(for: entry, server: server)
                    await playerEngine.play(tracks: [track], startIndex: 0)
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: isAudio ? "music.note" : "doc")
                        .font(.title3)
                        .foregroundStyle(isAudio ? .primary : .secondary)

                    VStack(alignment: .leading, spacing: 2) {
                        // Folder Browser mode intentionally displays remote entry filenames.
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
                                .background(Color(.tertiarySystemFill), in: Capsule())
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

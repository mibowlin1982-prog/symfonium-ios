import Core
import RemoteProviders
import SwiftUI

/// Remote directory browser used by `SourceEditForm`'s "新增資料夾" action.
/// Navigates the remote server via `env.listRemoteDirectory`, with manual path entry fallback.
public struct RemoteFolderPickerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env

    private let serverProfile: ServerProfile
    private let credentials: ServerCredentials?
    private let onSelectFolder: (String) -> Void

    @State private var currentPath: String
    @State private var directories: [RemoteFileEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var manualPath: String = "/music"
    @State private var showManualEntry = false

    public init(
        serverProfile: ServerProfile,
        credentials: ServerCredentials?,
        initialPath: String = "/",
        onSelectFolder: @escaping (String) -> Void
    ) {
        self.serverProfile = serverProfile
        self.credentials = credentials
        self.onSelectFolder = onSelectFolder
        let normalized = RemotePathUtilities.normalizePath(initialPath)
        _currentPath = State(initialValue: normalized)
        _manualPath = State(initialValue: normalized == "/" ? "/music" : normalized)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                breadcrumbBar

                Divider()
                    .opacity(0.35)

                Group {
                    if isLoading {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在讀取遠端資料夾…")
                                .font(.subheadline)
                                .foregroundStyle(SettingsPalette.secondaryText)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if let errorMessage {
                        ScrollView {
                            VStack(spacing: 14) {
                                Image(systemName: "wifi.exclamationmark")
                                    .font(.system(size: 38))
                                    .foregroundStyle(.orange)
                                Text("無法瀏覽遠端目錄")
                                    .font(.headline)
                                    .foregroundStyle(SettingsPalette.primaryText)
                                Text(errorMessage)
                                    .font(.footnote)
                                    .foregroundStyle(SettingsPalette.secondaryText)
                                    .multilineTextAlignment(.center)
                                HStack(spacing: 12) {
                                    Button("重試") {
                                        Task { await loadDirectory(currentPath) }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    Button("手動輸入路徑") {
                                        showManualEntry = true
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(28)
                        }
                    } else if directories.isEmpty {
                        ContentUnavailableView {
                            Label("沒有子資料夾", systemImage: "folder")
                        } description: {
                            Text("您可以直接選取目前目錄「\(currentPath)」。")
                        } actions: {
                            Button("手動輸入路徑") {
                                showManualEntry = true
                            }
                            .buttonStyle(.bordered)
                        }
                    } else {
                        List {
                            ForEach(directories) { entry in
                                Button {
                                    Task { await loadDirectory(entry.path) }
                                } label: {
                                    HStack(spacing: 12) {
                                        SettingsLeadingIcon("folder", tint: SettingsPalette.primaryAccent)
                                        Text(entry.name)
                                            .font(.system(size: 16, weight: .medium))
                                            .foregroundStyle(SettingsPalette.primaryText)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(SettingsPalette.secondaryText)
                                    }
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(SettingsPalette.cardSurface)
                            }
                        }
                        .scrollContentBackground(.hidden)
                        .refreshable {
                            await loadDirectory(currentPath)
                        }
                    }
                }
            }
            .background(SettingsPalette.background.ignoresSafeArea())
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 0) {
                    Divider().opacity(0.35)
                    HStack(spacing: 12) {
                        Button {
                            manualPath = currentPath == "/" ? "/music" : currentPath
                            showManualEntry = true
                        } label: {
                            Image(systemName: "keyboard")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(SettingsPalette.primaryAccent)
                                .frame(width: 48, height: 48)
                                .background(SettingsPalette.cardSurface, in: Circle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            onSelectFolder(RemotePathUtilities.normalizePath(currentPath))
                            dismiss()
                        } label: {
                            Text("選取此資料夾：\(displayFolderName(currentPath))")
                                .font(.system(size: 15.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(SettingsPalette.primaryAccent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(SettingsPalette.background.opacity(0.96))
                }
            }
            .navigationTitle("選擇媒體庫資料夾")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if currentPath != "/" {
                        Button {
                            Task { await loadDirectory(parentPath(of: currentPath)) }
                        } label: {
                            Image(systemName: "arrow.up")
                        }
                    }
                }
            }
            .task {
                await loadDirectory(currentPath)
            }
            .alert("手動輸入資料夾路徑", isPresented: $showManualEntry) {
                TextField("/music", text: $manualPath)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("加入") {
                    let normalized = RemotePathUtilities.normalizePath(manualPath)
                    onSelectFolder(normalized)
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("例如：/music、/audiobooks 或 /Shared/FLAC")
            }
        }
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button {
                    Task { await loadDirectory("/") }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "server.rack")
                        Text("/")
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(SettingsPalette.primaryAccent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(SettingsPalette.softAccentFill, in: Capsule())
                }
                .buttonStyle(.plain)

                ForEach(Array(pathSegments.enumerated()), id: \.offset) { idx, segment in
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(SettingsPalette.secondaryText)
                    let target = "/" + pathSegments.prefix(idx + 1).joined(separator: "/")
                    Button {
                        Task { await loadDirectory(target) }
                    } label: {
                        Text(segment)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(SettingsPalette.primaryText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(SettingsPalette.cardSurface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var pathSegments: [String] {
        currentPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private func parentPath(of path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1 else { return "/" }
        return "/" + parts.dropLast().joined(separator: "/")
    }

    private func displayFolderName(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return parts.last.map(String.init) ?? "/"
    }

    private func loadDirectory(_ path: String) async {
        let normalized = RemotePathUtilities.normalizePath(path)
        isLoading = true
        errorMessage = nil
        currentPath = normalized
        defer { isLoading = false }

        do {
            let entries = try await env.listRemoteDirectory(
                for: serverProfile,
                credentials: credentials,
                path: normalized
            )
            let filtered = entries.filter { entry in
                entry.isDirectory && !RemotePathUtilities.isIgnored(
                    name: entry.name,
                    patterns: serverProfile.ignoredDirectoryPatterns
                )
            }
            directories = filtered.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        } catch {
            directories = []
            errorMessage = error.localizedDescription
        }
    }
}

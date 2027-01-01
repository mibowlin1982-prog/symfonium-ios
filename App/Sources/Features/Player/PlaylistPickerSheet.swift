import Core
import SwiftUI
import UIKit

/// Spotify-inspired dark theme tokens scoped to the Playlist Picker sheet.
private enum PlaylistSheetTheme {
    static let canvas = Color(red: 0x12 / 255.0, green: 0x12 / 255.0, blue: 0x12 / 255.0)
    static let surface = Color(red: 0x18 / 255.0, green: 0x18 / 255.0, blue: 0x18 / 255.0)
    static let elevated = Color(red: 0x1F / 255.0, green: 0x1F / 255.0, blue: 0x1F / 255.0)
    static let accent = Color(red: 0x1E / 255.0, green: 0xD7 / 255.0, blue: 0x60 / 255.0)
    static let textPrimary = Color.white
    static let textSecondary = Color(red: 0xB3 / 255.0, green: 0xB3 / 255.0, blue: 0xB3 / 255.0)
    static let border = Color.white.opacity(0.08)
    static let destructive = Color(red: 0xE9 / 255.0, green: 0x4E / 255.0, blue: 0x4E / 255.0)
}

private struct PlaylistShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct PlaylistToast: Equatable {
    let message: String
    let isError: Bool
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Spotify-styled dark modal sheet for creating playlists, adding the current track
/// or queue, managing saved playlists, and exporting playlists as `.m3u8` / `.json`.
public struct PlaylistPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env: AppEnvironment?

    public let track: Track
    public let queueTracks: [Track]
    public var artworkURLProvider: (@Sendable (Track) -> URL?)?

    @State private var playlists: [Playlist] = []
    @State private var containingPlaylistIDs: Set<UUID> = []
    @State private var isLoading = true
    @State private var isMutating = false

    @State private var newName = ""
    @State private var newDescription = ""

    @State private var renameTarget: Playlist?
    @State private var renameText = ""
    @State private var deleteTarget: Playlist?

    @State private var shareItem: PlaylistShareItem?
    @State private var toast: PlaylistToast?
    @State private var toastTask: Task<Void, Never>?

    public init(
        track: Track,
        queueTracks: [Track] = [],
        artworkURLProvider: (@Sendable (Track) -> URL?)? = nil
    ) {
        self.track = track
        self.queueTracks = queueTracks
        self.artworkURLProvider = artworkURLProvider
    }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                PlaylistSheetTheme.canvas
                    .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 16) {
                        currentTrackCard
                        createPlaylistCard
                        existingPlaylistsSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 72)
                }

                if let toast {
                    toastBanner(toast)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("播放清單")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(PlaylistSheetTheme.canvas, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(PlaylistSheetTheme.textPrimary)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await reloadData()
        }
        .onDisappear {
            toastTask?.cancel()
        }
        .sheet(item: $shareItem) { item in
            ActivityShareSheet(url: item.url)
                .presentationDetents([.medium, .large])
        }
        .alert("重新命名播放清單", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("播放清單名稱", text: $renameText)
            Button("取消", role: .cancel) {
                renameTarget = nil
            }
            Button("儲存") {
                if let target = renameTarget {
                    Task { await renamePlaylist(target, to: renameText) }
                }
                renameTarget = nil
            }
        }
        .alert("刪除播放清單？", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )) {
            Button("取消", role: .cancel) {
                deleteTarget = nil
            }
            Button("刪除", role: .destructive) {
                if let target = deleteTarget {
                    Task { await deletePlaylist(target) }
                }
                deleteTarget = nil
            }
        } message: {
            if let target = deleteTarget {
                Text("確定要刪除「\(target.name)」嗎？此操作不會刪除媒體庫中的歌曲檔案。")
            }
        }
    }

    // MARK: - Track Preview Card

    private var currentTrackCard: some View {
        HStack(spacing: 12) {
            PlayerArtworkThumbnail(
                track: track,
                artworkURL: artworkURLProvider?(track),
                size: 52,
                cornerRadius: 8
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(TrackDisplayHelper.displayTitle(for: track))
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(PlaylistSheetTheme.textPrimary)
                    .lineLimit(1)

                Text(trackSubtitle)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(PlaylistSheetTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if queueTracks.count > 1 {
                Text("佇列 \(queueTracks.count) 首")
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundStyle(PlaylistSheetTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(PlaylistSheetTheme.accent.opacity(0.14))
                    .clipShape(Capsule())
            } else if queueTracks.isEmpty {
                Text("單曲")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(PlaylistSheetTheme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(PlaylistSheetTheme.accent.opacity(0.14))
                    .clipShape(Capsule())
            }
        }
        .padding(12)
        .background(PlaylistSheetTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PlaylistSheetTheme.border, lineWidth: 1)
        )
    }

    private var trackSubtitle: String {
        let artist = TrackDisplayHelper.displayArtist(for: track)
        if let album = TrackDisplayHelper.displayAlbum(for: track) {
            return "\(artist) · \(album)"
        }
        return artist
    }

    // MARK: - Create New Playlist Form

    private var createPlaylistCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(PlaylistSheetTheme.accent)
                Text("新增播放清單")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(PlaylistSheetTheme.textPrimary)
            }

            VStack(spacing: 10) {
                TextField(
                    "",
                    text: $newName,
                    prompt: Text("播放清單名稱").foregroundStyle(PlaylistSheetTheme.textSecondary)
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(false)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(PlaylistSheetTheme.textPrimary)
                .tint(PlaylistSheetTheme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(PlaylistSheetTheme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                TextField(
                    "",
                    text: $newDescription,
                    prompt: Text("描述（選填）").foregroundStyle(PlaylistSheetTheme.textSecondary)
                )
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(PlaylistSheetTheme.textPrimary)
                .tint(PlaylistSheetTheme.accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(PlaylistSheetTheme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Button {
                Task { await createPlaylistWithCurrentTrack() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .bold))
                    Text(queueTracks.isEmpty ? "建立並加入此曲目" : "建立並加入目前曲目")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundStyle(canCreateNamedPlaylist ? Color.black : PlaylistSheetTheme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    canCreateNamedPlaylist
                        ? PlaylistSheetTheme.accent
                        : PlaylistSheetTheme.elevated
                )
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            canCreateNamedPlaylist ? Color.clear : PlaylistSheetTheme.border,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(!canCreateNamedPlaylist || isMutating)

            if !queueTracks.isEmpty {
                Divider()
                    .background(PlaylistSheetTheme.border)

                Button {
                    Task { await saveQueueAsPlaylist() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 13, weight: .semibold))
                        Text("將目前佇列存為播放清單（\(queueTracks.count) 首）")
                            .font(.system(size: 13, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(PlaylistSheetTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(PlaylistSheetTheme.elevated)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(PlaylistSheetTheme.textSecondary.opacity(0.35), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isMutating)

                HStack(spacing: 10) {
                    exportPillButton(title: "佇列匯出 M3U8", systemImage: "square.and.arrow.up") {
                        exportQueue(format: .m3u8)
                    }
                    exportPillButton(title: "佇列匯出 JSON", systemImage: "curlybraces") {
                        exportQueue(format: .json)
                    }
                }
            }
        }
        .padding(14)
        .background(PlaylistSheetTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PlaylistSheetTheme.border, lineWidth: 1)
        )
    }

    private var canCreateNamedPlaylist: Bool {
        !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Existing Playlists Section

    private var existingPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("加入現有播放清單")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(PlaylistSheetTheme.textPrimary)
                Spacer()
                if !playlists.isEmpty {
                    Text("\(playlists.count) 個")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(PlaylistSheetTheme.textSecondary)
                }
            }
            .padding(.horizontal, 2)

            if isLoading {
                HStack {
                    Spacer()
                    ProgressView()
                        .tint(PlaylistSheetTheme.accent)
                        .padding(.vertical, 28)
                    Spacer()
                }
                .background(PlaylistSheetTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if playlists.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 28, weight: .regular))
                        .foregroundStyle(PlaylistSheetTheme.textSecondary)
                    Text("尚未建立播放清單")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(PlaylistSheetTheme.textPrimary)
                    Text("在上方輸入名稱即可建立並加入這首歌曲。")
                        .font(.system(size: 12))
                        .foregroundStyle(PlaylistSheetTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .padding(.horizontal, 16)
                .background(PlaylistSheetTheme.surface)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(PlaylistSheetTheme.border, lineWidth: 1)
                )
            } else {
                VStack(spacing: 10) {
                    ForEach(playlists) { playlist in
                        playlistRowCard(playlist)
                    }
                }
            }
        }
    }

    private func playlistRowCard(_ playlist: Playlist) -> some View {
        let isIncluded = containingPlaylistIDs.contains(playlist.id)

        return VStack(spacing: 10) {
            Button {
                Task { await addCurrentTrack(to: playlist) }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(PlaylistSheetTheme.elevated)
                            .frame(width: 44, height: 44)
                        Image(systemName: "music.note.list")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(
                                isIncluded
                                    ? PlaylistSheetTheme.accent
                                    : PlaylistSheetTheme.textSecondary
                            )
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(playlist.name)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(PlaylistSheetTheme.textPrimary)
                            .lineLimit(1)

                        Text("\(playlist.trackCount) 首曲目 • \(PlayerTimeFormatter.formatDuration(playlist.totalDuration))")
                            .font(.system(size: 12, weight: .regular).monospacedDigit())
                            .foregroundStyle(PlaylistSheetTheme.textSecondary)
                            .lineLimit(1)

                        if let desc = playlist.description, !desc.isEmpty {
                            Text(desc)
                                .font(.system(size: 11))
                                .foregroundStyle(PlaylistSheetTheme.textSecondary.opacity(0.85))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    Image(systemName: isIncluded ? "checkmark.circle.fill" : "plus.circle")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(
                            isIncluded
                                ? PlaylistSheetTheme.accent
                                : PlaylistSheetTheme.textSecondary
                        )
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isMutating)
            .accessibilityLabel(isIncluded ? "已在 \(playlist.name) 中" : "加入 \(playlist.name)")

            HStack(spacing: 8) {
                exportPillButton(title: "匯出 M3U8", systemImage: "square.and.arrow.up") {
                    Task { await exportPlaylist(playlist, format: .m3u8) }
                }
                exportPillButton(title: "匯出 JSON", systemImage: "curlybraces") {
                    Task { await exportPlaylist(playlist, format: .json) }
                }

                Spacer(minLength: 0)

                Menu {
                    Button {
                        renameText = playlist.name
                        renameTarget = playlist
                    } label: {
                        Label("重新命名", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        deleteTarget = playlist
                    } label: {
                        Label("刪除播放清單", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(PlaylistSheetTheme.textSecondary)
                        .frame(width: 30, height: 30)
                        .background(PlaylistSheetTheme.elevated)
                        .clipShape(Circle())
                }
                .accessibilityLabel("更多播放清單選項")
            }
        }
        .padding(12)
        .background(PlaylistSheetTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isIncluded ? PlaylistSheetTheme.accent.opacity(0.45) : PlaylistSheetTheme.border,
                    lineWidth: 1
                )
        )
    }

    private func exportPillButton(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(PlaylistSheetTheme.textPrimary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(PlaylistSheetTheme.elevated)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isMutating)
    }

    private func toastBanner(_ toast: PlaylistToast) -> some View {
        HStack(spacing: 8) {
            Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(toast.isError ? PlaylistSheetTheme.destructive : Color.black)

            Text(toast.message)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(toast.isError ? PlaylistSheetTheme.textPrimary : Color.black)
                .lineLimit(2)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(toast.isError ? PlaylistSheetTheme.elevated : PlaylistSheetTheme.accent)
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
    }

    // MARK: - Data & Actions

    private func reloadData() async {
        guard let env else {
            isLoading = false
            return
        }
        let fetched = await env.allPlaylists()
        let containing = await env.playlistIDs(containingTrack: track.id)
        playlists = fetched
        containingPlaylistIDs = containing
        isLoading = false
    }

    private func createPlaylistWithCurrentTrack() async {
        guard let env else {
            showToast("資料庫尚未就緒", isError: true)
            return
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast("請輸入播放清單名稱", isError: true)
            return
        }

        isMutating = true
        defer { isMutating = false }

        do {
            let created = try await env.createPlaylist(
                name: trimmed,
                description: newDescription,
                trackIDs: [track.id]
            )
            newName = ""
            newDescription = ""
            await reloadData()
            showToast("已建立「\(created.name)」並加入目前曲目")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    private func saveQueueAsPlaylist() async {
        guard let env else {
            showToast("資料庫尚未就緒", isError: true)
            return
        }
        guard !queueTracks.isEmpty else {
            showToast("目前播放佇列是空的", isError: true)
            return
        }

        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDesc = newDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetName = trimmed.isEmpty ? defaultQueuePlaylistName() : trimmed

        isMutating = true
        defer { isMutating = false }

        do {
            let created = try await env.createPlaylist(
                name: targetName,
                description: trimmedDesc.isEmpty ? "由目前播放佇列建立" : trimmedDesc,
                trackIDs: queueTracks.map(\.id)
            )
            newName = ""
            newDescription = ""
            await reloadData()
            showToast("已將佇列存為「\(created.name)」（\(created.trackCount) 首）")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    private func addCurrentTrack(to playlist: Playlist) async {
        guard let env else {
            showToast("資料庫尚未就緒", isError: true)
            return
        }

        isMutating = true
        defer { isMutating = false }

        do {
            let added = try await env.addTrack(track, toPlaylist: playlist.id)
            await reloadData()
            if added {
                showToast("已加入「\(playlist.name)」")
            } else {
                showToast("此曲目已在「\(playlist.name)」中")
            }
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    private func renamePlaylist(_ playlist: Playlist, to rawName: String) async {
        guard let env else { return }
        do {
            try await env.renamePlaylist(id: playlist.id, name: rawName)
            await reloadData()
            showToast("已重新命名播放清單")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    private func deletePlaylist(_ playlist: Playlist) async {
        guard let env else { return }
        do {
            try await env.deletePlaylist(id: playlist.id)
            await reloadData()
            showToast("已刪除「\(playlist.name)」")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    private func exportPlaylist(_ playlist: Playlist, format: PlaylistExportFormat) async {
        guard let env else {
            showToast("資料庫尚未就緒", isError: true)
            return
        }
        isMutating = true
        defer { isMutating = false }

        let tracks = await env.tracks(inPlaylist: playlist.id)
        guard !tracks.isEmpty else {
            showToast("「\(playlist.name)」內沒有曲目可匯出", isError: true)
            return
        }
        do {
            let url = try PlaylistExporter.writeTemporaryFile(
                playlist: playlist,
                tracks: tracks,
                format: format
            )
            shareItem = PlaylistShareItem(url: url)
        } catch {
            showToast("匯出失敗：\(error.localizedDescription)", isError: true)
        }
    }

    private func exportQueue(format: PlaylistExportFormat) {
        guard !queueTracks.isEmpty else {
            showToast("目前播放佇列是空的", isError: true)
            return
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDesc = newDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let exportName = trimmed.isEmpty ? defaultQueuePlaylistName() : trimmed
        do {
            let url = try PlaylistExporter.writeTemporaryFile(
                name: exportName,
                description: trimmedDesc.isEmpty ? "由目前播放佇列匯出" : trimmedDesc,
                tracks: queueTracks,
                format: format
            )
            shareItem = PlaylistShareItem(url: url)
        } catch {
            showToast("匯出失敗：\(error.localizedDescription)", isError: true)
        }
    }

    private func defaultQueuePlaylistName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        return "目前佇列 \(formatter.string(from: Date()))"
    }

    private func showToast(_ message: String, isError: Bool = false) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
            toast = PlaylistToast(message: message, isError: isError)
        }
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                toast = nil
            }
        }
    }
}

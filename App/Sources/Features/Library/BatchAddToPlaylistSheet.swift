import Core
import Indexer
import SwiftUI

/// Sendable helper for resolving cached album artwork URLs inside `@Sendable` closures.
public enum PlaylistArtworkLookup {
    public nonisolated static func cachesDirectory() -> URL {
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root.appendingPathComponent("Artwork", isDirectory: true)
    }

    public nonisolated static func cachedURL(
        for track: Track,
        size: ArtworkSize = .grid300,
        directory: URL
    ) -> URL? {
        let hash: String
        if let existing = track.artworkHash, !existing.isEmpty {
            hash = existing
        } else {
            hash = ArtworkCache.albumHash(
                albumTitle: track.albumTitle,
                albumArtist: track.albumArtistName ?? track.artistName
            )
        }
        let url = directory.appendingPathComponent("\(hash)_\(size.filenameSuffix).jpg", isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public nonisolated static func provider(size: ArtworkSize = .grid300) -> @Sendable (Track) -> URL? {
        let directory = cachesDirectory()
        return { track in
            cachedURL(for: track, size: size, directory: directory)
        }
    }
}

/// Payload identifying a collection of tracks (e.g., an album or multi-selected albums)
/// to batch-add to a new or existing playlist.
public struct PlaylistBatchTarget: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let subtitle: String?
    public let tracks: [Track]
    public let suggestedPlaylistName: String?
    public let artworkHash: String?

    public init(
        title: String,
        subtitle: String? = nil,
        tracks: [Track],
        suggestedPlaylistName: String? = nil,
        artworkHash: String? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.tracks = tracks
        self.suggestedPlaylistName = suggestedPlaylistName
        self.artworkHash = artworkHash
    }
}

/// Spotify-styled modal sheet for batch-adding an entire album (or multiple selected albums)
/// into an existing playlist or a newly created playlist.
public struct BatchAddToPlaylistSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppEnvironment.self) private var env

    public let target: PlaylistBatchTarget
    public var onCompleted: ((String) -> Void)?

    @State private var playlists: [Playlist] = []
    @State private var isLoading = true
    @State private var isMutating = false
    @State private var newName: String
    @State private var newDescription = ""
    @State private var errorMessage: String?

    public init(
        target: PlaylistBatchTarget,
        onCompleted: ((String) -> Void)? = nil
    ) {
        self.target = target
        self.onCompleted = onCompleted
        self._newName = State(initialValue: target.suggestedPlaylistName ?? "")
    }

    private var canCreate: Bool {
        !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !target.tracks.isEmpty && !isMutating
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    targetPreviewCard
                    createPlaylistCard
                    existingPlaylistsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(OlienPalette.background.ignoresSafeArea())
            .navigationTitle("加入播放清單")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task {
                await reloadPlaylists()
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Target Preview

    private var targetPreviewCard: some View {
        HStack(spacing: 12) {
            ArtworkImageView(
                artworkHash: target.artworkHash ?? target.tracks.first.map { env.effectiveArtworkHash(for: $0) },
                fallbackTitle: target.title,
                size: .grid300,
                cornerRadius: OlienRadius.small
            )
            .frame(width: 52, height: 52)

            VStack(alignment: .leading, spacing: 3) {
                Text(target.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    if let subtitle = target.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .lineLimit(1)
                        Text("•")
                    }
                    Text("\(target.tracks.count) 首歌曲")
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .background(OlienPalette.surface, in: RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous))
    }

    // MARK: - Create New Playlist

    private var createPlaylistCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(OlienPalette.primaryAccent)
                Text("建立新播放清單")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
            }

            VStack(spacing: 10) {
                TextField("播放清單名稱", text: $newName)
                    .textInputAutocapitalization(.never)
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(OlienPalette.surfaceElevated, in: RoundedRectangle(cornerRadius: OlienRadius.tile, style: .continuous))

                TextField("描述（選填）", text: $newDescription)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(OlienPalette.surfaceElevated, in: RoundedRectangle(cornerRadius: OlienRadius.tile, style: .continuous))
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(OlienPalette.semanticNegative)
            }

            Button {
                Task { await createAndAddAll() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .bold))
                    Text("建立並加入全部（\(target.tracks.count) 首）")
                        .font(.subheadline.weight(.bold))
                }
                .foregroundStyle(OlienPalette.quickActionForeground)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(
                    canCreate
                        ? OlienPalette.quickActionFill
                        : OlienPalette.quickActionFill.opacity(0.42),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!canCreate)
        }
        .padding(14)
        .background(OlienPalette.surface, in: RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous))
    }

    // MARK: - Existing Playlists

    private var existingPlaylistsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("加入現有播放清單")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.primary)
                Spacer()
                if !playlists.isEmpty {
                    Text("\(playlists.count) 個")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 2)

            if isLoading {
                HStack {
                    Spacer()
                    ProgressView()
                        .tint(OlienPalette.primaryAccent)
                        .padding(.vertical, 24)
                    Spacer()
                }
                .background(OlienPalette.surface, in: RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous))
            } else if playlists.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "music.note.list")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                    Text("尚未建立播放清單")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("在上方輸入名稱即可建立並加入整張專輯。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(OlienPalette.surface, in: RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous))
            } else {
                VStack(spacing: 8) {
                    ForEach(playlists) { playlist in
                        Button {
                            Task { await addAll(to: playlist) }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: OlienRadius.small, style: .continuous)
                                        .fill(OlienPalette.surfaceElevated)
                                        .frame(width: 44, height: 44)
                                    Image(systemName: "music.note.list")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(OlienPalette.primaryAccent)
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.name)
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(playlist.trackCount) 首歌曲 • \(LibraryFormatters.totalDuration(playlist.totalDuration))")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 4)

                                Image(systemName: "plus.circle")
                                    .font(.system(size: 21, weight: .semibold))
                                    .foregroundStyle(OlienPalette.primaryAccent)
                            }
                            .padding(12)
                            .background(OlienPalette.surface, in: RoundedRectangle(cornerRadius: OlienRadius.card, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isMutating)
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func reloadPlaylists() async {
        playlists = await env.allPlaylists()
        isLoading = false
    }

    private func createAndAddAll() async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !target.tracks.isEmpty else {
            errorMessage = "請輸入播放清單名稱"
            return
        }
        let trimmedDesc = newDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        isMutating = true
        errorMessage = nil
        do {
            let created = try await env.createPlaylist(
                name: trimmed,
                description: trimmedDesc.isEmpty ? nil : trimmedDesc,
                trackIDs: target.tracks.map(\.id)
            )
            onCompleted?("已建立「\(created.name)」並加入 \(created.trackCount) 首歌曲")
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isMutating = false
        }
    }

    private func addAll(to playlist: Playlist) async {
        guard !target.tracks.isEmpty else { return }
        isMutating = true
        errorMessage = nil
        do {
            let addedCount = try await env.addTracks(target.tracks, toPlaylist: playlist.id)
            if addedCount == 0 {
                onCompleted?("所有曲目已在「\(playlist.name)」中")
            } else {
                onCompleted?("已將 \(addedCount) 首加入「\(playlist.name)」")
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            isMutating = false
        }
    }
}

import AudioEngine
import CarPlay
import Core
import GRDB
import Indexer
import MediaPlayer
import UIKit

/// Bridges `CPNowPlayingTemplate.shared`, `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`,
/// and `AudioPlayerEngine` for CarPlay, including Up Next queue presentation and
/// Synology DS223 waking / offline fallback handling.
@MainActor
public final class CarPlayNowPlayingBridge: NSObject, CPNowPlayingTemplateObserver {
    private let database: AppDatabase?
    private let playerEngine: AudioPlayerEngine?
    private let offlineCacheManager: OfflineCacheManager
    private let artworkCache: ArtworkCache

    private weak var interfaceController: CPInterfaceController?
    private var stateObservationTask: Task<Void, Never>?
    private var lastSyncedTrackID: UUID?
    private var lastSyncedState: PlaybackState?

    public init(
        database: AppDatabase?,
        playerEngine: AudioPlayerEngine?,
        offlineCacheManager: OfflineCacheManager,
        artworkCache: ArtworkCache
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self.offlineCacheManager = offlineCacheManager
        self.artworkCache = artworkCache
        super.init()
    }

    deinit {
        stateObservationTask?.cancel()
    }

    // MARK: - Lifecycle

    /// Configures `CPNowPlayingTemplate.shared`, registers as observer, ensures remote commands
    /// are active, and starts observing playback state for artwork/offline updates.
    public func attach(to interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController

        let nowPlaying = CPNowPlayingTemplate.shared
        nowPlaying.isUpNextButtonEnabled = true
        nowPlaying.isAlbumArtistButtonEnabled = true
        nowPlaying.add(self)

        playerEngine?.nowPlayingBridge.registerRemoteCommands()
        startObservingPlayerState()
    }

    /// Removes `CPNowPlayingTemplateObserver` and stops state observation.
    public func detach() {
        stateObservationTask?.cancel()
        stateObservationTask = nil
        CPNowPlayingTemplate.shared.remove(self)
        interfaceController = nil
    }

    /// Pushes `CPNowPlayingTemplate.shared` if it is not already the top template.
    public func pushNowPlayingIfNeeded() async {
        guard let interfaceController else { return }
        if interfaceController.topTemplate === CPNowPlayingTemplate.shared {
            return
        }
        try? await interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
    }

    // MARK: - CPNowPlayingTemplateObserver

    nonisolated public func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in
            self?.handleUpNextButtonTapped()
        }
    }

    private func handleUpNextButtonTapped() {
        guard let interfaceController, let playerEngine else { return }
        let queueItems = Array(playerEngine.queue.items.prefix(CPListTemplate.maximumItemCount))
        let currentIndex = playerEngine.queue.currentIndex

        let listItems: [CPListItem] = queueItems.enumerated().map { index, queueItem in
            let track = queueItem.track
            let detail = track.albumTitle.map { "\(track.artistName) • \($0)" } ?? track.artistName
            let item = CPListItem(text: track.title, detailText: detail)
            item.isPlaying = (index == currentIndex)
            loadThumbnail(albumHash: track.artworkHash, into: item)
            item.handler = { [weak playerEngine, weak interfaceController] _, completion in
                Task { @MainActor in
                    let tracks = queueItems.map(\.track)
                    await playerEngine?.play(tracks: tracks, startIndex: index)
                    _ = try? await interfaceController?.popTemplate(animated: true)
                    completion()
                }
            }
            return item
        }

        let upNextTemplate = CPListTemplate(
            title: "Up Next",
            sections: [CPListSection(items: listItems)]
        )
        upNextTemplate.emptyViewTitleVariants = ["Queue Empty"]
        interfaceController.pushTemplate(upNextTemplate, animated: true, completion: nil)
    }

    nonisolated public func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in
            self?.handleAlbumArtistButtonTapped()
        }
    }

    private func handleAlbumArtistButtonTapped() {
        guard let interfaceController,
              let database,
              let currentTrack = playerEngine?.currentTrack else {
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let tracks = try await database.dbWriter.read { db in
                    if let albumID = currentTrack.albumID {
                        return try Track.fetchAll(
                            db,
                            sql: """
                                SELECT * FROM tracks
                                WHERE album_id = ?
                                ORDER BY COALESCE(disc_number, 1) ASC, COALESCE(track_number, 0) ASC
                                LIMIT ?
                                """,
                            arguments: [albumID.uuidString, CPListTemplate.maximumItemCount]
                        )
                    } else {
                        return try Track.fetchAll(
                            db,
                            sql: """
                                SELECT * FROM tracks
                                WHERE artist = ? COLLATE NOCASE
                                ORDER BY title COLLATE NOCASE ASC
                                LIMIT ?
                                """,
                            arguments: [currentTrack.artistName, CPListTemplate.maximumItemCount]
                        )
                    }
                }

                let listItems = tracks.enumerated().map { index, track in
                    let item = CPListItem(text: track.title, detailText: track.artistName)
                    item.isPlaying = (track.id == currentTrack.id)
                    self.loadThumbnail(albumHash: track.artworkHash, into: item)
                    item.handler = { [weak self] _, completion in
                        Task { @MainActor [weak self] in
                            await self?.playerEngine?.play(tracks: tracks, startIndex: index)
                            _ = try? await interfaceController.popTemplate(animated: true)
                            completion()
                        }
                    }
                    return item
                }

                let title = currentTrack.albumTitle ?? currentTrack.artistName
                let list = CPListTemplate(title: title, sections: [CPListSection(items: listItems)])
                _ = try await interfaceController.pushTemplate(list, animated: true)
            } catch {
                // Keep playback uninterrupted if lookup fails.
            }
        }
    }

    // MARK: - DS223 Waking & Offline Fallback

    /// Presents a driver-safe `CPAlertTemplate` when remote playback fails (e.g., DS223 unreachable
    /// or cellular drop) with a one-tap option to switch to Offline cached tracks.
    public func handlePlaybackFailure(message: String) async {
        guard let interfaceController else { return }

        let offlineTracks = await CarPlayMediaHelpers.fetchOfflineTracks(
            database: database,
            offlineCacheManager: offlineCacheManager
        )
        var actions: [CPAlertAction] = []

        if !offlineTracks.isEmpty {
            let playOfflineAction = CPAlertAction(title: "Play Offline", style: .default) { [weak self, weak interfaceController] _ in
                Task { @MainActor [weak self] in
                    interfaceController?.dismissTemplate(animated: true, completion: nil)
                    await self?.playerEngine?.play(tracks: offlineTracks, startIndex: 0)
                    await self?.pushNowPlayingIfNeeded()
                }
            }
            actions.append(playOfflineAction)
        }

        let dismissAction = CPAlertAction(title: "Dismiss", style: .cancel) { [weak interfaceController] _ in
            interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        actions.append(dismissAction)

        let title = offlineTracks.isEmpty
            ? "NAS Unavailable"
            : "NAS Unavailable — Offline Ready"
        let alert = CPAlertTemplate(titleVariants: [title, message], actions: actions)
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }

    // MARK: - State & Artwork Synchronization

    private func startObservingPlayerState() {
        stateObservationTask?.cancel()
        stateObservationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let playerEngine = self.playerEngine else { return }
                let track = playerEngine.currentTrack
                let state = playerEngine.playbackState

                if track?.id != self.lastSyncedTrackID || state != self.lastSyncedState {
                    self.lastSyncedTrackID = track?.id
                    self.lastSyncedState = state
                    await self.syncNowPlayingMetadata(track: track, state: state, engine: playerEngine)
                }

                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private func syncNowPlayingMetadata(
        track: Track?,
        state: PlaybackState,
        engine: AudioPlayerEngine
    ) async {
        let rate: Double
        switch state {
        case .playing:
            rate = 1.0
        case .loading, .buffering, .paused, .idle, .casted, .error:
            rate = 0.0
        }

        var artworkImage: UIImage?
        if let hash = track?.artworkHash, !hash.isEmpty {
            if let fullURL = await artworkCache.cachedArtworkURL(albumHash: hash, size: .nowPlaying1000) {
                artworkImage = await Task.detached(priority: .utility) {
                    UIImage(contentsOfFile: fullURL.path)
                }.value
            } else if let gridURL = await artworkCache.cachedArtworkURL(albumHash: hash, size: .grid300) {
                artworkImage = await Task.detached(priority: .utility) {
                    UIImage(contentsOfFile: gridURL.path)
                }.value
            }
        }

        engine.nowPlayingBridge.updateNowPlaying(
            track: track,
            elapsedTime: engine.elapsedTime,
            duration: engine.duration,
            playbackRate: rate,
            artworkImage: artworkImage
        )
    }

    private func loadThumbnail(albumHash: String?, into item: CPListItem) {
        CarPlayMediaHelpers.loadThumbnail(albumHash: albumHash, artworkCache: artworkCache, into: item)
    }
}

/// Shared internal helpers for CarPlay list artwork and offline-track queries.
enum CarPlayMediaHelpers {
    @MainActor
    static func loadThumbnail(albumHash: String?, artworkCache: ArtworkCache, into item: CPListItem) {
        guard let albumHash, !albumHash.isEmpty else {
            item.setImage(UIImage(systemName: "music.note"))
            return
        }
        Task {
            guard let url = await artworkCache.cachedArtworkURL(albumHash: albumHash, size: .grid300) else {
                await MainActor.run {
                    item.setImage(UIImage(systemName: "music.note"))
                }
                return
            }
            let image = await Task.detached(priority: .utility) {
                UIImage(contentsOfFile: url.path)
            }.value
            await MainActor.run {
                item.setImage(image ?? UIImage(systemName: "music.note"))
            }
        }
    }

    static func fetchOfflineTracks(
        database: AppDatabase?,
        offlineCacheManager: OfflineCacheManager
    ) async -> [Track] {
        guard let database else { return [] }
        do {
            let candidates = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE is_offline_available = 1 OR offline_cached_path IS NOT NULL
                        ORDER BY title COLLATE NOCASE ASC
                        LIMIT ?
                        """,
                    arguments: [CPListTemplate.maximumItemCount]
                )
            }
            var verified: [Track] = []
            for track in candidates {
                if await offlineCacheManager.isCached(track) {
                    verified.append(track)
                }
            }
            return verified
        } catch {
            return []
        }
    }
}

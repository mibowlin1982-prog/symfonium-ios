import AudioEngine
import CarPlay
import Core
import GRDB
import Indexer
import MediaPlayer
import UIKit

/// Bridges `CPNowPlayingTemplate.shared`, `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`,
/// and `AudioPlayerEngine` for CarPlay, including Spotify-style playback mode controls
/// (Shuffle, Repeat Off/All/One, Favorite), Up Next queue presentation, and Synology DS223
/// waking / offline fallback handling.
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
    private var lastSyncedShuffle: Bool?
    private var lastSyncedRepeat: RepeatMode?
    private var lastSyncedFavorite: Bool?

    private var shuffleButton: CPNowPlayingShuffleButton?
    private var repeatButton: CPNowPlayingRepeatButton?
    private var isPlaybackModeCommandsRegistered = false
    nonisolated(unsafe) private var playbackModeCommandTokens: [(MPRemoteCommand, Any)] = []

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
        for (command, token) in playbackModeCommandTokens {
            command.removeTarget(token)
        }
    }

    // MARK: - Lifecycle

    /// Configures `CPNowPlayingTemplate.shared`, registers observer and remote commands
    /// (including Shuffle / Repeat), sets Spotify-style Now Playing buttons, and begins
    /// bidirectional state observation.
    public func attach(to interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController

        let nowPlaying = CPNowPlayingTemplate.shared
        nowPlaying.isUpNextButtonEnabled = true
        nowPlaying.upNextTitle = "待播清單"
        nowPlaying.isAlbumArtistButtonEnabled = true
        nowPlaying.add(self)

        playerEngine?.nowPlayingBridge.registerRemoteCommands()
        registerPlaybackModeRemoteCommands()
        configureNowPlayingButtons()
        syncPlaybackModesNow()
        startObservingPlayerState()
    }

    /// Removes `CPNowPlayingTemplateObserver`, unregisters CarPlay playback-mode remote commands,
    /// and stops state observation.
    public func detach() {
        stateObservationTask?.cancel()
        stateObservationTask = nil
        unregisterPlaybackModeRemoteCommands()
        CPNowPlayingTemplate.shared.remove(self)
        shuffleButton = nil
        repeatButton = nil
        lastSyncedTrackID = nil
        lastSyncedState = nil
        lastSyncedShuffle = nil
        lastSyncedRepeat = nil
        lastSyncedFavorite = nil
        interfaceController = nil
    }

    /// Pushes `CPNowPlayingTemplate.shared` if it is not already the top template.
    public func pushNowPlayingIfNeeded() async {
        guard let interfaceController else { return }
        if interfaceController.topTemplate === CPNowPlayingTemplate.shared {
            return
        }
        _ = try? await interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
    }

    /// Immediately synchronizes `MPRemoteCommandCenter` shuffle/repeat state and custom
    /// favorite button state with `AudioPlayerEngine` / `PlaybackQueue`.
    public func syncPlaybackModesNow() {
        guard let playerEngine else { return }
        let isShuffled = playerEngine.queue.isShuffled
        let repeatMode = playerEngine.queue.repeatMode
        let isFavorite = playerEngine.currentTrack?.isFavorite ?? false

        applyRemotePlaybackModes(isShuffled: isShuffled, repeatMode: repeatMode)
        if lastSyncedFavorite != isFavorite {
            updateFavoriteButtonAppearance(isFavorite: isFavorite)
        }

        lastSyncedShuffle = isShuffled
        lastSyncedRepeat = repeatMode
        lastSyncedFavorite = isFavorite
    }

    // MARK: - Spotify-Style Now Playing Buttons

    private func configureNowPlayingButtons() {
        let shuffle = CPNowPlayingShuffleButton { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.toggleShuffleMode()
            }
        }
        let repeatBtn = CPNowPlayingRepeatButton { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cycleRepeatMode()
            }
        }
        self.shuffleButton = shuffle
        self.repeatButton = repeatBtn

        let isFavorite = playerEngine?.currentTrack?.isFavorite ?? false
        let favoriteBtn = makeFavoriteButton(isFavorite: isFavorite)
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([shuffle, repeatBtn, favoriteBtn])
        lastSyncedFavorite = isFavorite
    }

    private func makeFavoriteButton(isFavorite: Bool) -> CPNowPlayingImageButton {
        let symbolName = isFavorite ? "heart.fill" : "heart"
        let image = UIImage(systemName: symbolName) ?? UIImage()
        let button = CPNowPlayingImageButton(image: image) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.toggleFavoriteForCurrentTrack()
            }
        }
        button.isSelected = isFavorite
        button.isEnabled = (playerEngine?.currentTrack != nil)
        return button
    }

    private func updateFavoriteButtonAppearance(isFavorite: Bool) {
        guard let shuffle = shuffleButton, let repeatBtn = repeatButton else {
            configureNowPlayingButtons()
            return
        }
        let favoriteBtn = makeFavoriteButton(isFavorite: isFavorite)
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([shuffle, repeatBtn, favoriteBtn])
    }

    private func toggleShuffleMode() {
        guard let playerEngine else { return }
        let enabled = playerEngine.queue.toggleShuffle()
        applyRemotePlaybackModes(isShuffled: enabled, repeatMode: playerEngine.queue.repeatMode)
        lastSyncedShuffle = enabled
    }

    private func cycleRepeatMode() {
        guard let playerEngine else { return }
        let nextMode = playerEngine.queue.cycleRepeatMode()
        applyRemotePlaybackModes(isShuffled: playerEngine.queue.isShuffled, repeatMode: nextMode)
        lastSyncedRepeat = nextMode
    }

    private func toggleFavoriteForCurrentTrack() async {
        guard let playerEngine, let track = playerEngine.currentTrack, let database else { return }
        let nextValue = !track.isFavorite
        let trackID = track.id.uuidString
        do {
            try await database.dbWriter.write { db in
                try db.execute(
                    sql: "UPDATE tracks SET is_favorite = ? WHERE id = ?",
                    arguments: [nextValue, trackID]
                )
            }
            playerEngine.updateCurrentTrackFavorite(nextValue, trackID: track.id)
            updateFavoriteButtonAppearance(isFavorite: nextValue)
            lastSyncedFavorite = nextValue
        } catch {
            // Leave playback uninterrupted if favorite persistence fails.
        }
    }

    // MARK: - MPRemoteCommandCenter Shuffle / Repeat Sync

    private func registerPlaybackModeRemoteCommands() {
        guard !isPlaybackModeCommandsRegistered else { return }
        isPlaybackModeCommandsRegistered = true

        let center = MPRemoteCommandCenter.shared()

        let shuffleToken = Self.addRemoteTarget(to: center.changeShuffleModeCommand) { [weak self] event in
            guard let shuffleEvent = event as? MPChangeShuffleModeCommandEvent else {
                return .commandFailed
            }
            let enableShuffle = (shuffleEvent.shuffleType != .off)
            Task { @MainActor [weak self] in
                guard let self, let playerEngine = self.playerEngine else { return }
                playerEngine.queue.setShuffled(enableShuffle)
                self.applyRemotePlaybackModes(
                    isShuffled: playerEngine.queue.isShuffled,
                    repeatMode: playerEngine.queue.repeatMode
                )
                self.lastSyncedShuffle = playerEngine.queue.isShuffled
            }
            return .success
        }
        center.changeShuffleModeCommand.isEnabled = true
        playbackModeCommandTokens.append((center.changeShuffleModeCommand, shuffleToken))

        let repeatToken = Self.addRemoteTarget(to: center.changeRepeatModeCommand) { [weak self] event in
            guard let repeatEvent = event as? MPChangeRepeatModeCommandEvent else {
                return .commandFailed
            }
            let mode: RepeatMode
            switch repeatEvent.repeatType {
            case .off:
                mode = .off
            case .all:
                mode = .all
            case .one:
                mode = .one
            @unknown default:
                mode = .off
            }
            Task { @MainActor [weak self] in
                guard let self, let playerEngine = self.playerEngine else { return }
                playerEngine.queue.setRepeatMode(mode)
                self.applyRemotePlaybackModes(
                    isShuffled: playerEngine.queue.isShuffled,
                    repeatMode: playerEngine.queue.repeatMode
                )
                self.lastSyncedRepeat = playerEngine.queue.repeatMode
            }
            return .success
        }
        center.changeRepeatModeCommand.isEnabled = true
        playbackModeCommandTokens.append((center.changeRepeatModeCommand, repeatToken))
    }

    private func unregisterPlaybackModeRemoteCommands() {
        for (command, token) in playbackModeCommandTokens {
            command.removeTarget(token)
        }
        playbackModeCommandTokens.removeAll()
        isPlaybackModeCommandsRegistered = false
    }

    private func applyRemotePlaybackModes(isShuffled: Bool, repeatMode: RepeatMode) {
        let center = MPRemoteCommandCenter.shared()
        center.changeShuffleModeCommand.isEnabled = true
        center.changeShuffleModeCommand.currentShuffleType = isShuffled ? .items : .off

        center.changeRepeatModeCommand.isEnabled = true
        switch repeatMode {
        case .off:
            center.changeRepeatModeCommand.currentRepeatType = .off
        case .all:
            center.changeRepeatModeCommand.currentRepeatType = .all
        case .one:
            center.changeRepeatModeCommand.currentRepeatType = .one
        }
    }

    nonisolated private static func addRemoteTarget(
        to command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) -> Any {
        command.addTarget(handler: handler)
    }

    // MARK: - CPNowPlayingTemplateObserver

    nonisolated public func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in
            self?.presentUpNextTemplate()
        }
    }

    /// Pushes the Up Next queue template (`待播清單`) onto CarPlay.
    public func presentUpNextTemplate() {
        guard let interfaceController, let playerEngine else { return }
        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let allItems = playerEngine.queue.items
        let currentIndex = playerEngine.queue.currentIndex

        // Center the visible window around the currently playing item when queue > maximumItemCount.
        let windowStart: Int
        if allItems.count > maxItems, let currentIndex {
            let preferredStart = max(0, currentIndex - 3)
            windowStart = min(preferredStart, allItems.count - maxItems)
        } else {
            windowStart = 0
        }
        let windowEnd = min(allItems.count, windowStart + maxItems)
        let visibleSlice = Array(allItems[windowStart..<windowEnd])

        let listItems: [CPListItem] = visibleSlice.enumerated().map { offset, queueItem in
            let absoluteIndex = windowStart + offset
            let track = queueItem.track
            let detail = track.albumTitle.map { "\(track.artistName) • \($0)" } ?? track.artistName
            let item = CPListItem(text: track.title, detailText: detail)
            item.isPlaying = (absoluteIndex == currentIndex)
            CarPlayMediaHelpers.loadThumbnail(
                albumHash: track.artworkHash,
                artworkCache: artworkCache,
                placeholderSystemName: "music.note",
                into: item
            )
            item.handler = { [weak playerEngine, weak interfaceController] _, completion in
                Task { @MainActor in
                    let tracks = allItems.map(\.track)
                    await playerEngine?.play(tracks: tracks, startIndex: absoluteIndex)
                    _ = try? await interfaceController?.popTemplate(animated: true)
                    completion()
                }
            }
            return item
        }

        let upNextTemplate = CPListTemplate(
            title: "待播清單",
            sections: listItems.isEmpty ? [] : [CPListSection(items: listItems)]
        )
        upNextTemplate.emptyViewTitleVariants = ["待播清單是空的"]
        upNextTemplate.emptyViewSubtitleVariants = ["選擇專輯、播放清單或歌手開始播放"]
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
        let maxItems = max(1, CPListTemplate.maximumItemCount)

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
                            arguments: [albumID.uuidString, maxItems]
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
                            arguments: [currentTrack.artistName, maxItems]
                        )
                    }
                }

                let listItems = tracks.enumerated().map { index, track in
                    let item = CPListItem(text: track.title, detailText: track.artistName)
                    item.isPlaying = (track.id == currentTrack.id)
                    CarPlayMediaHelpers.loadThumbnail(
                        albumHash: track.artworkHash,
                        artworkCache: self.artworkCache,
                        placeholderSystemName: "music.note",
                        into: item
                    )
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

        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let offlineTracks = await CarPlayMediaHelpers.fetchOfflineTracks(
            database: database,
            offlineCacheManager: offlineCacheManager,
            limit: maxItems
        )
        var actions: [CPAlertAction] = []

        if !offlineTracks.isEmpty {
            let playOfflineAction = CPAlertAction(title: "播放離線快取", style: .default) { [weak self, weak interfaceController] _ in
                Task { @MainActor [weak self] in
                    interfaceController?.dismissTemplate(animated: true, completion: nil)
                    await self?.playerEngine?.play(tracks: offlineTracks, startIndex: 0)
                    await self?.pushNowPlayingIfNeeded()
                }
            }
            actions.append(playOfflineAction)
        }

        let dismissAction = CPAlertAction(title: "關閉", style: .cancel) { [weak interfaceController] _ in
            interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        actions.append(dismissAction)

        let title = offlineTracks.isEmpty
            ? "NAS 暫時無法連線"
            : "NAS 暫時無法連線 — 可播放離線快取"
        let alert = CPAlertTemplate(titleVariants: [title, message], actions: actions)
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }

    // MARK: - State, Artwork & Playback Mode Synchronization

    private func startObservingPlayerState() {
        stateObservationTask?.cancel()
        stateObservationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let playerEngine = self.playerEngine else { return }
                let track = playerEngine.currentTrack
                let state = playerEngine.playbackState
                let isShuffled = playerEngine.queue.isShuffled
                let repeatMode = playerEngine.queue.repeatMode
                let isFavorite = track?.isFavorite ?? false

                if isShuffled != self.lastSyncedShuffle || repeatMode != self.lastSyncedRepeat {
                    self.lastSyncedShuffle = isShuffled
                    self.lastSyncedRepeat = repeatMode
                    self.applyRemotePlaybackModes(isShuffled: isShuffled, repeatMode: repeatMode)
                }

                if track?.id != self.lastSyncedTrackID || isFavorite != self.lastSyncedFavorite {
                    self.lastSyncedFavorite = isFavorite
                    self.updateFavoriteButtonAppearance(isFavorite: isFavorite)
                }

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
            rate = Double(engine.playbackRate)
        case .casted:
            rate = engine.isCastPlaying ? 1.0 : 0.0
        case .loading, .buffering, .paused, .idle, .error:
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
}

/// Shared internal helpers for CarPlay list artwork, formatting, and offline-track queries.
enum CarPlayMediaHelpers {
    @MainActor
    private static let thumbnailCache = NSCache<NSString, UIImage>()

    @MainActor
    static func loadThumbnail(
        albumHash: String?,
        artworkCache: ArtworkCache,
        placeholderSystemName: String = "music.note",
        into item: CPListItem
    ) {
        let placeholder = UIImage(systemName: placeholderSystemName)
        guard let albumHash, !albumHash.isEmpty else {
            item.setImage(placeholder)
            return
        }

        let cacheKey = albumHash as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            item.setImage(cached)
            return
        }

        item.setImage(placeholder)
        Task {
            guard let url = await artworkCache.cachedArtworkURL(albumHash: albumHash, size: .grid300) else {
                return
            }
            let image = await Task.detached(priority: .utility) {
                UIImage(contentsOfFile: url.path)
            }.value
            guard let image else { return }
            await MainActor.run {
                thumbnailCache.setObject(image, forKey: cacheKey)
                item.setImage(image)
            }
        }
    }

    static func fetchOfflineTracks(
        database: AppDatabase?,
        offlineCacheManager: OfflineCacheManager,
        limit: Int
    ) async -> [Track] {
        guard let database else { return [] }
        let safeLimit = max(1, limit)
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
                    arguments: [safeLimit]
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

    static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let totalMinutes = Int((seconds / 60.0).rounded())
        if totalMinutes < 1 {
            return "\(Int(seconds.rounded())) 秒"
        }
        if totalMinutes < 60 {
            return "\(totalMinutes) 分"
        }
        let hours = totalMinutes / 60
        let remainingMinutes = totalMinutes % 60
        return remainingMinutes > 0 ? "\(hours) 小時 \(remainingMinutes) 分" : "\(hours) 小時"
    }

    static func formatTrackTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let total = Int(seconds.rounded())
        let minutes = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", minutes, secs)
    }
}

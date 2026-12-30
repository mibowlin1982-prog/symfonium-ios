import AudioEngine
import CarPlay
import Core
import GRDB
import Indexer
import UIKit

/// Builds and populates the CarPlay `CPTabBarTemplate` with 4 concise audio-entitled tabs
/// (`Home`, `Library`, `Playlists`, `Offline`), enforcing `<= 3` navigation levels and
/// `CPListTemplate.maximumItemCount`.
@MainActor
public final class CarPlayTabBuilder {
    private let database: AppDatabase?
    private let playerEngine: AudioPlayerEngine?
    private let offlineCacheManager: OfflineCacheManager
    private let artworkCache: ArtworkCache
    private weak var nowPlayingBridge: CarPlayNowPlayingBridge?
    private weak var interfaceController: CPInterfaceController?

    private var homeTemplate: CPListTemplate?
    private var libraryTemplate: CPListTemplate?
    private var playlistsTemplate: CPListTemplate?
    private var offlineTemplate: CPListTemplate?

    public init(
        database: AppDatabase?,
        playerEngine: AudioPlayerEngine?,
        offlineCacheManager: OfflineCacheManager,
        artworkCache: ArtworkCache,
        nowPlayingBridge: CarPlayNowPlayingBridge? = nil
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self.offlineCacheManager = offlineCacheManager
        self.artworkCache = artworkCache
        self.nowPlayingBridge = nowPlayingBridge
    }

    // MARK: - Root Tab Bar (4 Tabs, Depth = 1)

    /// Creates the root `CPTabBarTemplate` containing Home, Library, Playlists, and Offline tabs.
    public func buildRootTabBar(interfaceController: CPInterfaceController) -> CPTabBarTemplate {
        self.interfaceController = interfaceController

        let home = CPListTemplate(title: "Home", sections: [])
        home.tabTitle = "Home"
        home.tabImage = UIImage(systemName: "house.fill")
        home.emptyViewTitleVariants = ["No Recent Music"]
        home.emptyViewSubtitleVariants = ["Play music to see recent tracks and mixes."]
        self.homeTemplate = home

        let library = buildLibraryRootTemplate()
        self.libraryTemplate = library

        let playlists = CPListTemplate(title: "Playlists", sections: [])
        playlists.tabTitle = "Playlists"
        playlists.tabImage = UIImage(systemName: "music.note.list")
        playlists.emptyViewTitleVariants = ["No Playlists"]
        playlists.emptyViewSubtitleVariants = ["Create playlists in your library."]
        self.playlistsTemplate = playlists

        let offline = CPListTemplate(title: "Offline", sections: [])
        offline.tabTitle = "Offline"
        offline.tabImage = UIImage(systemName: "arrow.down.circle.fill")
        offline.emptyViewTitleVariants = ["No Offline Tracks"]
        offline.emptyViewSubtitleVariants = ["Cached tracks appear here for tunnels and weak signal."]
        self.offlineTemplate = offline

        return CPTabBarTemplate(templates: [home, library, playlists, offline])
    }

    /// Asynchronously refreshes all 4 root tabs from `AppDatabase` and `OfflineCacheManager`.
    public func refreshAllTabs() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in await self.refreshHomeTab() }
            group.addTask { @MainActor in await self.refreshPlaylistsTab() }
            group.addTask { @MainActor in await self.refreshOfflineTab() }
        }
    }

    // MARK: - Tab 1: Home (Recently Played & Quick Mixes)

    public func refreshHomeTab() async {
        guard let homeTemplate else { return }
        guard let database else {
            homeTemplate.updateSections([])
            return
        }

        do {
            let recentTracks = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE last_played_at IS NOT NULL
                        ORDER BY last_played_at DESC
                        LIMIT ?
                        """,
                    arguments: [min(25, CPListTemplate.maximumItemCount)]
                )
            }

            var sections: [CPListSection] = []

            let quickMixes = buildQuickMixItems(database: database)
            if !quickMixes.isEmpty {
                sections.append(CPListSection(items: quickMixes, header: "Quick Mixes", sectionIndexTitle: nil))
            }

            let maxRecent = max(0, CPListTemplate.maximumItemCount - quickMixes.count)
            let cappedRecent = Array(recentTracks.prefix(maxRecent))
            if !cappedRecent.isEmpty {
                let items = cappedRecent.enumerated().map { index, track in
                    makeTrackItem(track, queueTracks: cappedRecent, startIndex: index)
                }
                sections.append(CPListSection(items: items, header: "Recently Played", sectionIndexTitle: nil))
            }

            homeTemplate.updateSections(sections)
        } catch {
            homeTemplate.updateSections([])
        }
    }

    private func buildQuickMixItems(database: AppDatabase) -> [CPListItem] {
        let recentMix = CPListItem(text: "Recently Added Mix", detailText: "Newest lossless tracks")
        recentMix.setImage(UIImage(systemName: "sparkles"))
        recentMix.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.playQueryMix(
                    sql: "SELECT * FROM tracks ORDER BY added_at DESC LIMIT ?",
                    limit: 50
                )
                completion()
            }
        }

        let favoritesMix = CPListItem(text: "Favorites Mix", detailText: "Your starred tracks")
        favoritesMix.setImage(UIImage(systemName: "heart.fill"))
        favoritesMix.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.playQueryMix(
                    sql: "SELECT * FROM tracks WHERE is_favorite = 1 ORDER BY RANDOM() LIMIT ?",
                    limit: 50
                )
                completion()
            }
        }

        let randomMix = CPListItem(text: "Random Mix", detailText: "Shuffle across your library")
        randomMix.setImage(UIImage(systemName: "shuffle"))
        randomMix.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.playQueryMix(
                    sql: "SELECT * FROM tracks ORDER BY RANDOM() LIMIT ?",
                    limit: 50
                )
                completion()
            }
        }

        return [recentMix, favoritesMix, randomMix]
    }

    private func playQueryMix(sql: String, limit: Int) async {
        guard let database else { return }
        do {
            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(db, sql: sql, arguments: [limit])
            }
            await startPlayback(tracks: tracks, startIndex: 0)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    // MARK: - Tab 2: Library (Albums, Artists, Genres) — Depth <= 3

    private func buildLibraryRootTemplate() -> CPListTemplate {
        let albumsItem = CPListItem(text: "Albums", detailText: "Browse by album")
        albumsItem.accessoryType = .disclosureIndicator
        albumsItem.setImage(UIImage(systemName: "square.stack.fill"))
        albumsItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.pushAlbumsList()
                completion()
            }
        }

        let artistsItem = CPListItem(text: "Artists", detailText: "Browse by artist")
        artistsItem.accessoryType = .disclosureIndicator
        artistsItem.setImage(UIImage(systemName: "music.mic"))
        artistsItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.pushArtistsList()
                completion()
            }
        }

        let genresItem = CPListItem(text: "Genres", detailText: "Browse by genre")
        genresItem.accessoryType = .disclosureIndicator
        genresItem.setImage(UIImage(systemName: "guitars.fill"))
        genresItem.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.pushGenresList()
                completion()
            }
        }

        let section = CPListSection(items: [albumsItem, artistsItem, genresItem])
        let template = CPListTemplate(title: "Library", sections: [section])
        template.tabTitle = "Library"
        template.tabImage = UIImage(systemName: "music.note.house.fill")
        return template
    }

    private func pushAlbumsList() async {
        guard let database, let interfaceController else { return }
        do {
            let albums = try await database.dbWriter.read { db in
                try Album.fetchAll(
                    db,
                    sql: "SELECT * FROM albums ORDER BY title COLLATE NOCASE ASC LIMIT ?",
                    arguments: [CPListTemplate.maximumItemCount]
                )
            }
            let items = albums.map { album in
                let item = CPListItem(
                    text: album.title,
                    detailText: "\(album.albumArtist) • \(album.trackCount) tracks"
                )
                item.accessoryType = .disclosureIndicator
                loadArtworkThumbnail(albumHash: album.artworkHash, into: item)
                item.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushTracksForAlbum(album)
                        completion()
                    }
                }
                return item
            }

            let list = CPListTemplate(
                title: "Albums",
                sections: [CPListSection(items: items)]
            )
            list.emptyViewTitleVariants = ["No Albums"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func pushTracksForAlbum(_ album: Album) async {
        guard let database, let interfaceController else { return }
        do {
            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE album_id = ?
                        ORDER BY COALESCE(disc_number, 1) ASC, COALESCE(track_number, 0) ASC, title COLLATE NOCASE ASC
                        LIMIT ?
                        """,
                    arguments: [album.id.uuidString, CPListTemplate.maximumItemCount]
                )
            }
            let items = tracks.enumerated().map { index, track in
                makeTrackItem(track, queueTracks: tracks, startIndex: index)
            }
            let list = CPListTemplate(
                title: album.title,
                sections: [CPListSection(items: items)]
            )
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func pushArtistsList() async {
        guard let database, let interfaceController else { return }
        do {
            let artists = try await database.dbWriter.read { db in
                try Artist.fetchAll(
                    db,
                    sql: "SELECT * FROM artists ORDER BY name COLLATE NOCASE ASC LIMIT ?",
                    arguments: [CPListTemplate.maximumItemCount]
                )
            }
            let items = artists.map { artist in
                let item = CPListItem(
                    text: artist.name,
                    detailText: "\(artist.albumCount) albums • \(artist.trackCount) tracks"
                )
                item.accessoryType = .disclosureIndicator
                loadArtworkThumbnail(albumHash: artist.artworkHash, into: item)
                item.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushTracksForArtist(artist)
                        completion()
                    }
                }
                return item
            }

            let list = CPListTemplate(
                title: "Artists",
                sections: [CPListSection(items: items)]
            )
            list.emptyViewTitleVariants = ["No Artists"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func pushTracksForArtist(_ artist: Artist) async {
        guard let database, let interfaceController else { return }
        do {
            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE artist_id = ? OR artist = ? COLLATE NOCASE
                        ORDER BY COALESCE(album, '') COLLATE NOCASE ASC, COALESCE(track_number, 0) ASC
                        LIMIT ?
                        """,
                    arguments: [artist.id.uuidString, artist.name, CPListTemplate.maximumItemCount]
                )
            }
            let items = tracks.enumerated().map { index, track in
                makeTrackItem(track, queueTracks: tracks, startIndex: index)
            }
            let list = CPListTemplate(
                title: artist.name,
                sections: [CPListSection(items: items)]
            )
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func pushGenresList() async {
        guard let database, let interfaceController else { return }
        do {
            let genres = try await database.dbWriter.read { db in
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT DISTINCT genre FROM tracks
                        WHERE genre IS NOT NULL AND TRIM(genre) != ''
                        ORDER BY genre COLLATE NOCASE ASC
                        LIMIT ?
                        """,
                    arguments: [CPListTemplate.maximumItemCount]
                )
            }
            let items = genres.map { genre in
                let item = CPListItem(text: genre, detailText: nil)
                item.accessoryType = .disclosureIndicator
                item.setImage(UIImage(systemName: "guitars.fill"))
                item.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushTracksForGenre(genre)
                        completion()
                    }
                }
                return item
            }

            let list = CPListTemplate(
                title: "Genres",
                sections: [CPListSection(items: items)]
            )
            list.emptyViewTitleVariants = ["No Genres"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func pushTracksForGenre(_ genre: String) async {
        guard let database, let interfaceController else { return }
        do {
            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE genre = ? COLLATE NOCASE
                        ORDER BY artist COLLATE NOCASE ASC, title COLLATE NOCASE ASC
                        LIMIT ?
                        """,
                    arguments: [genre, CPListTemplate.maximumItemCount]
                )
            }
            let items = tracks.enumerated().map { index, track in
                makeTrackItem(track, queueTracks: tracks, startIndex: index)
            }
            let list = CPListTemplate(
                title: genre,
                sections: [CPListSection(items: items)]
            )
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    // MARK: - Tab 3: Playlists (User & Smart Playlists)

    public func refreshPlaylistsTab() async {
        guard let playlistsTemplate else { return }
        guard let database else {
            playlistsTemplate.updateSections([])
            return
        }

        do {
            let (smartPlaylists, userPlaylists) = try await database.dbWriter.read { db in
                let smart = try SmartPlaylistRule.fetchAll(
                    db,
                    sql: "SELECT * FROM smart_playlists ORDER BY name COLLATE NOCASE ASC LIMIT ?",
                    arguments: [CPListTemplate.maximumItemCount]
                )
                let user = try Playlist.fetchAll(
                    db,
                    sql: "SELECT * FROM playlists ORDER BY name COLLATE NOCASE ASC LIMIT ?",
                    arguments: [CPListTemplate.maximumItemCount]
                )
                return (smart, user)
            }

            var sections: [CPListSection] = []
            let maxTotal = CPListTemplate.maximumItemCount

            let smartItems = Array(smartPlaylists.prefix(maxTotal)).map { rule in
                let item = CPListItem(text: rule.name, detailText: "Smart Playlist")
                item.accessoryType = .disclosureIndicator
                item.setImage(UIImage(systemName: "wand.and.stars"))
                item.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushTracksForSmartPlaylist(rule)
                        completion()
                    }
                }
                return item
            }
            if !smartItems.isEmpty {
                sections.append(CPListSection(items: smartItems, header: "Smart Playlists", sectionIndexTitle: nil))
            }

            let remaining = max(0, maxTotal - smartItems.count)
            let userItems = Array(userPlaylists.prefix(remaining)).map { playlist in
                let item = CPListItem(text: playlist.name, detailText: "\(playlist.trackCount) tracks")
                item.accessoryType = .disclosureIndicator
                item.setImage(UIImage(systemName: "music.note.list"))
                item.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushTracksForPlaylist(playlist)
                        completion()
                    }
                }
                return item
            }
            if !userItems.isEmpty {
                sections.append(CPListSection(items: userItems, header: "Playlists", sectionIndexTitle: nil))
            }

            playlistsTemplate.updateSections(sections)
        } catch {
            playlistsTemplate.updateSections([])
        }
    }

    private func pushTracksForSmartPlaylist(_ rule: SmartPlaylistRule) async {
        guard let database, let interfaceController else { return }
        do {
            let tracks = try await database.dbWriter.read { db in
                try SmartPlaylistQueryBuilder.fetchTracks(for: rule, in: db)
            }
            let capped = Array(tracks.prefix(CPListTemplate.maximumItemCount))
            let items = capped.enumerated().map { index, track in
                makeTrackItem(track, queueTracks: capped, startIndex: index)
            }
            let list = CPListTemplate(title: rule.name, sections: [CPListSection(items: items)])
            list.emptyViewTitleVariants = ["No Matching Tracks"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func pushTracksForPlaylist(_ playlist: Playlist) async {
        guard let database, let interfaceController else { return }
        do {
            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT tracks.*
                        FROM tracks
                        JOIN playlist_tracks ON playlist_tracks.track_id = tracks.id
                        WHERE playlist_tracks.playlist_id = ?
                        ORDER BY playlist_tracks.position ASC
                        LIMIT ?
                        """,
                    arguments: [playlist.id.uuidString, CPListTemplate.maximumItemCount]
                )
            }
            let items = tracks.enumerated().map { index, track in
                makeTrackItem(track, queueTracks: tracks, startIndex: index)
            }
            let list = CPListTemplate(title: playlist.name, sections: [CPListSection(items: items)])
            list.emptyViewTitleVariants = ["Playlist Empty"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    // MARK: - Tab 4: Offline (Cached / Downloaded Tracks)

    public func refreshOfflineTab() async {
        guard let offlineTemplate else { return }
        guard let database else {
            offlineTemplate.updateSections([])
            return
        }

        let tracks = await CarPlayMediaHelpers.fetchOfflineTracks(
            database: database,
            offlineCacheManager: offlineCacheManager
        )

        let capped = Array(tracks.prefix(CPListTemplate.maximumItemCount))
        let items = capped.enumerated().map { index, track in
            makeTrackItem(track, queueTracks: capped, startIndex: index)
        }
        let sections = items.isEmpty ? [] : [CPListSection(items: items)]
        offlineTemplate.updateSections(sections)
    }

    // MARK: - Shared Helpers

    private func makeTrackItem(_ track: Track, queueTracks: [Track], startIndex: Int) -> CPListItem {
        let detail = track.albumTitle.map { "\(track.artistName) • \($0)" } ?? track.artistName
        let item = CPListItem(text: track.title, detailText: detail)
        item.isPlaying = (playerEngine?.currentTrack?.id == track.id)
        loadArtworkThumbnail(albumHash: track.artworkHash, into: item)
        item.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.startPlayback(tracks: queueTracks, startIndex: startIndex)
                completion()
            }
        }
        return item
    }

    private func loadArtworkThumbnail(albumHash: String?, into item: CPListItem) {
        CarPlayMediaHelpers.loadThumbnail(albumHash: albumHash, artworkCache: artworkCache, into: item)
    }

    private func startPlayback(tracks: [Track], startIndex: Int) async {
        guard let playerEngine, !tracks.isEmpty else { return }
        await playerEngine.play(tracks: tracks, startIndex: startIndex)

        if case .error(let message) = playerEngine.playbackState {
            await nowPlayingBridge?.handlePlaybackFailure(message: message)
            return
        }

        await nowPlayingBridge?.pushNowPlayingIfNeeded()
    }

    private func presentPlaybackErrorAlert(message: String) {
        guard let interfaceController else { return }
        let okAction = CPAlertAction(title: "OK", style: .default) { [weak interfaceController] _ in
            interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        let alert = CPAlertTemplate(titleVariants: [message], actions: [okAction])
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }
}

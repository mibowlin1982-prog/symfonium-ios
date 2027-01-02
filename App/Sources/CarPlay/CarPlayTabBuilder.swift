import AudioEngine
import CarPlay
import Core
import GRDB
import Indexer
import UIKit

/// Builds and populates the Spotify-style CarPlay `CPTabBarTemplate`:
/// - Core 4 tabs: **首頁 (Home)**, **專輯 (Albums)**, **播放清單 (Playlists)**, **歌手 (Artists)**
/// - Optional 5th tab when `CPTabBarTemplate.maximumTabCount >= 5`: **歌曲 (Songs)**
///
/// Enforces `CPTabBarTemplate.maximumTabCount`, `CPListTemplate.maximumItemCount`,
/// `CPListTemplate.maximumSectionCount`, and in-place pagination so large libraries
/// (12,000+ tracks) browse smoothly without stalling or exceeding CarPlay limits.
@MainActor
public final class CarPlayTabBuilder: NSObject, CPTabBarTemplateDelegate {
    private let database: AppDatabase?
    private let playerEngine: AudioPlayerEngine?
    private let offlineCacheManager: OfflineCacheManager
    private let artworkCache: ArtworkCache
    private weak var nowPlayingBridge: CarPlayNowPlayingBridge?
    private weak var interfaceController: CPInterfaceController?

    private var homeTemplate: CPListTemplate?
    private var albumsTemplate: CPListTemplate?
    private var playlistsTemplate: CPListTemplate?
    private var artistsTemplate: CPListTemplate?
    private var songsTemplate: CPListTemplate?

    private var albumsPage: Int = 0
    private var artistsPage: Int = 0
    private var songsPage: Int = 0

    private static let randomMixLimit = 200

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
        super.init()
    }

    private static func boolSetting(_ key: String, defaultValue: Bool = true) -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }

    // MARK: - Root Tab Bar (Respecting `maximumTabCount` & User Settings)

    /// Creates the Spotify-style root `CPTabBarTemplate`.
    public func buildRootTabBar(interfaceController: CPInterfaceController) -> CPTabBarTemplate {
        self.interfaceController = interfaceController

        let maxTabs = max(1, CPTabBarTemplate.maximumTabCount)
        let showHome = Self.boolSetting("olein.carplay.showHome")
        let showLibrary = Self.boolSetting("olein.carplay.showLibrary")
        let showPlaylists = Self.boolSetting("olein.carplay.showPlaylists")

        let home = CPListTemplate(title: "首頁", sections: [])
        home.tabTitle = "首頁"
        home.tabImage = UIImage(systemName: "house.fill")
        home.emptyViewTitleVariants = ["尚無最近播放"]
        home.emptyViewSubtitleVariants = ["開始播放音樂後會顯示於此"]

        let albums = CPListTemplate(title: "專輯", sections: [])
        albums.tabTitle = "專輯"
        albums.tabImage = UIImage(systemName: "square.stack.fill")
        albums.emptyViewTitleVariants = ["尚無專輯"]
        albums.emptyViewSubtitleVariants = ["完成音樂庫掃描後會顯示於此"]

        let playlists = CPListTemplate(title: "播放清單", sections: [])
        playlists.tabTitle = "播放清單"
        playlists.tabImage = UIImage(systemName: "music.note.list")
        playlists.emptyViewTitleVariants = ["尚無播放清單"]
        playlists.emptyViewSubtitleVariants = ["請在 iPhone 的 Olein Player 建立播放清單"]

        let artists = CPListTemplate(title: "歌手", sections: [])
        artists.tabTitle = "歌手"
        artists.tabImage = UIImage(systemName: "music.mic")
        artists.emptyViewTitleVariants = ["尚無歌手"]
        artists.emptyViewSubtitleVariants = ["完成音樂庫掃描後會顯示於此"]

        let songs = CPListTemplate(title: "歌曲", sections: [])
        songs.tabTitle = "歌曲"
        songs.tabImage = UIImage(systemName: "music.note")
        songs.emptyViewTitleVariants = ["尚無歌曲"]
        songs.emptyViewSubtitleVariants = ["完成音樂庫掃描後會顯示於此"]

        var tabs: [CPTemplate] = []
        var tabNames: [String] = []
        self.homeTemplate = nil
        self.albumsTemplate = nil
        self.playlistsTemplate = nil
        self.artistsTemplate = nil
        self.songsTemplate = nil

        if showHome {
            self.homeTemplate = home
            tabs.append(home)
            tabNames.append("首頁")
        }
        if showLibrary {
            self.albumsTemplate = albums
            tabs.append(albums)
            tabNames.append("專輯")
        }
        if showPlaylists {
            self.playlistsTemplate = playlists
            tabs.append(playlists)
            tabNames.append("播放清單")
        }
        if showLibrary {
            self.artistsTemplate = artists
            tabs.append(artists)
            tabNames.append("歌手")
            if tabs.count < maxTabs {
                self.songsTemplate = songs
                tabs.append(songs)
                tabNames.append("歌曲")
            }
        }

        // Ensure CPTabBarTemplate always has at least one tab even if all toggles are off.
        if tabs.isEmpty {
            self.homeTemplate = home
            tabs.append(home)
            tabNames.append("首頁")
        }

        let visibleTabs = Array(tabs.prefix(maxTabs))
        let visibleNames = Array(tabNames.prefix(maxTabs))
        AppLogger.shared.info("CarPlay", "Built root tab bar: [\(visibleNames.joined(separator: ", "))] (maxTabs=\(maxTabs))")

        let tabBar = CPTabBarTemplate(templates: visibleTabs)
        tabBar.delegate = self
        return tabBar
    }

    /// Asynchronously refreshes all visible root tabs from `AppDatabase` and `OfflineCacheManager`.
    public func refreshAllTabs() async {
        async let homeTask: Void = refreshHomeTab()
        async let albumsTask: Void = refreshAlbumsTab(page: albumsPage)
        async let playlistsTask: Void = refreshPlaylistsTab()
        async let artistsTask: Void = refreshArtistsTab(page: artistsPage)
        async let songsTask: Void = refreshSongsTab(page: songsPage)
        _ = await (homeTask, albumsTask, playlistsTask, artistsTask, songsTask)
    }

    // MARK: - CPTabBarTemplateDelegate

    nonisolated public func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        let selectedID = ObjectIdentifier(selectedTemplate)
        Task { @MainActor [weak self] in
            await self?.handleTabSelected(identifier: selectedID)
        }
    }

    private func handleTabSelected(identifier: ObjectIdentifier) async {
        if let homeTemplate, ObjectIdentifier(homeTemplate) == identifier {
            await refreshHomeTab()
        } else if let playlistsTemplate, ObjectIdentifier(playlistsTemplate) == identifier {
            await refreshPlaylistsTab()
        } else if let albumsTemplate, ObjectIdentifier(albumsTemplate) == identifier {
            await refreshAlbumsTab(page: albumsPage)
        } else if let artistsTemplate, ObjectIdentifier(artistsTemplate) == identifier {
            await refreshArtistsTab(page: artistsPage)
        } else if let songsTemplate, ObjectIdentifier(songsTemplate) == identifier {
            await refreshSongsTab(page: songsPage)
        }
    }

    // MARK: - Tab 1: 首頁 (Quick Access + Recently Played)

    public func refreshHomeTab() async {
        guard let homeTemplate else { return }
        guard let database else {
            homeTemplate.updateSections([])
            return
        }

        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let stats = try await database.dbWriter.read { db in
                let recent = try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE last_played_at IS NOT NULL
                        ORDER BY last_played_at DESC
                        LIMIT ?
                        """,
                    arguments: [min(25, maxItems)]
                )
                let favCount = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM tracks WHERE is_favorite = 1"
                ) ?? 0
                let totalCount = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM tracks"
                ) ?? 0
                let offlineCount = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM tracks WHERE is_offline_available = 1 OR offline_cached_path IS NOT NULL"
                ) ?? 0
                return (recent, favCount, totalCount, offlineCount)
            }

            let (recentTracks, favoriteCount, totalTrackCount, offlineCount) = stats

            var quickItems: [CPListItem] = []

            // 1. 繼續播放
            if let activeTrack = playerEngine?.currentTrack {
                let resumeItem = CPListItem(
                    text: "繼續播放",
                    detailText: "\(activeTrack.title) • \(activeTrack.artistName)"
                )
                resumeItem.isPlaying = (playerEngine?.playbackState == .playing)
                loadArtworkThumbnail(
                    albumHash: activeTrack.artworkHash,
                    placeholderSystemName: "play.circle.fill",
                    into: resumeItem
                )
                resumeItem.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        guard let self else { completion(); return }
                        if self.playerEngine?.playbackState == .paused {
                            self.playerEngine?.resume()
                        } else if self.playerEngine?.playbackState == .idle {
                            await self.playerEngine?.play()
                        }
                        await self.nowPlayingBridge?.pushNowPlayingIfNeeded()
                        completion()
                    }
                }
                quickItems.append(resumeItem)
            } else if let latestTrack = recentTracks.first {
                let resumeItem = CPListItem(
                    text: "繼續播放",
                    detailText: "\(latestTrack.title) • \(latestTrack.artistName)"
                )
                loadArtworkThumbnail(
                    albumHash: latestTrack.artworkHash,
                    placeholderSystemName: "play.circle.fill",
                    into: resumeItem
                )
                resumeItem.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.startPlayback(tracks: recentTracks, startIndex: 0, shuffle: false)
                        completion()
                    }
                }
                quickItems.append(resumeItem)
            }

            // 2. 我的最愛
            let favoritesItem = CPListItem(
                text: "我的最愛",
                detailText: favoriteCount > 0 ? "\(favoriteCount) 首歌曲" : "尚無收藏歌曲"
            )
            favoritesItem.setImage(UIImage(systemName: "heart.fill"))
            favoritesItem.isEnabled = favoriteCount > 0
            if favoriteCount > 0 {
                favoritesItem.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.playQueryMix(
                            sql: "SELECT * FROM tracks WHERE is_favorite = 1 ORDER BY title COLLATE NOCASE ASC LIMIT ?",
                            limit: Self.randomMixLimit,
                            shuffle: false
                        )
                        completion()
                    }
                }
            }
            quickItems.append(favoritesItem)

            // 3. 隨機播放全部
            let shuffleAllItem = CPListItem(
                text: "隨機播放全部",
                detailText: totalTrackCount > 0 ? "從 \(totalTrackCount) 首音樂庫隨機播放" : "尚無歌曲"
            )
            shuffleAllItem.setImage(UIImage(systemName: "shuffle"))
            shuffleAllItem.isEnabled = totalTrackCount > 0
            if totalTrackCount > 0 {
                shuffleAllItem.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.playRandomLibraryMix()
                        completion()
                    }
                }
            }
            quickItems.append(shuffleAllItem)

            // 4. 離線快取 (controlled by olein.carplay.showOffline, always accessible on 4-tab head units)
            if Self.boolSetting("olein.carplay.showOffline") {
                let offlineItem = CPListItem(
                    text: "離線快取",
                    detailText: offlineCount > 0 ? "\(offlineCount) 首已快取" : "無網路時可播放已快取歌曲"
                )
                offlineItem.setImage(UIImage(systemName: "arrow.down.circle.fill"))
                offlineItem.accessoryType = .disclosureIndicator
                offlineItem.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushOfflineTracksList()
                        completion()
                    }
                }
                quickItems.append(offlineItem)
            }

            // 5. 待播清單
            let queueCount = playerEngine?.queue.count ?? 0
            if queueCount > 0 {
                let queueItem = CPListItem(
                    text: "待播清單",
                    detailText: "\(queueCount) 首歌曲"
                )
                queueItem.setImage(UIImage(systemName: "list.bullet"))
                queueItem.accessoryType = .disclosureIndicator
                queueItem.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        self?.nowPlayingBridge?.presentUpNextTemplate()
                        completion()
                    }
                }
                quickItems.append(queueItem)
            }

            var sections: [CPListSection] = []
            let cappedQuick = Array(quickItems.prefix(maxItems))
            sections.append(CPListSection(items: cappedQuick, header: "快速存取", sectionIndexTitle: nil))

            let remainingSlots = max(0, maxItems - cappedQuick.count)
            if remainingSlots > 0, !recentTracks.isEmpty, maxSections >= 2 {
                let cappedRecent = Array(recentTracks.prefix(remainingSlots))
                let recentItems = cappedRecent.enumerated().map { index, track in
                    makeTrackItem(track, queueTracks: cappedRecent, startIndex: index)
                }
                sections.append(CPListSection(items: recentItems, header: "最近播放", sectionIndexTitle: nil))
            }

            homeTemplate.updateSections(capSections(sections, maxItems: maxItems, maxSections: maxSections))
        } catch {
            homeTemplate.updateSections([])
        }
    }

    // MARK: - Tab 2: 專輯 (Albums with Artwork & In-Place Pagination)

    public func refreshAlbumsTab(page requestedPage: Int = 0) async {
        guard let albumsTemplate else { return }
        guard let database else {
            albumsTemplate.updateSections([])
            return
        }

        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let totalCount = try await database.dbWriter.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM albums") ?? 0
            }

            guard totalCount > 0 else {
                albumsPage = 0
                albumsTemplate.updateSections([])
                return
            }

            let paging = paginationParameters(totalCount: totalCount, requestedPage: requestedPage, maxItems: maxItems)
            albumsPage = paging.page

            let albums = try await database.dbWriter.read { db in
                try Album.fetchAll(
                    db,
                    sql: "SELECT * FROM albums ORDER BY title COLLATE NOCASE ASC LIMIT ? OFFSET ?",
                    arguments: [paging.fetchLimit, paging.offset]
                )
            }

            var items: [CPListItem] = []

            if paging.hasPrev {
                items.append(makeNavigationItem(title: "← 上一頁", detail: "返回較前專輯") { [weak self] in
                    await self?.refreshAlbumsTab(page: paging.page - 1)
                })
            }

            for album in albums {
                let detail = album.trackCount > 0
                    ? "\(album.albumArtist) • \(album.trackCount) 首"
                    : album.albumArtist
                let item = CPListItem(text: album.title, detailText: detail)
                item.accessoryType = .disclosureIndicator
                loadArtworkThumbnail(
                    albumHash: album.artworkHash,
                    placeholderSystemName: "square.stack.fill",
                    into: item
                )
                item.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushTracksForAlbum(album)
                        completion()
                    }
                }
                items.append(item)
            }

            if paging.hasNext {
                let shownEnd = paging.offset + albums.count
                items.append(makeNavigationItem(title: "下一頁 →", detail: "第 \(shownEnd + 1)–\(min(totalCount, shownEnd + paging.pageSize)) / 共 \(totalCount) 張") { [weak self] in
                    await self?.refreshAlbumsTab(page: paging.page + 1)
                })
            }

            let header = totalCount > maxItems
                ? "專輯 (\(paging.offset + 1)–\(paging.offset + albums.count) / \(totalCount))"
                : nil
            let section = CPListSection(items: items, header: header, sectionIndexTitle: nil)
            albumsTemplate.updateSections(capSections([section], maxItems: maxItems, maxSections: maxSections))
        } catch {
            albumsTemplate.updateSections([])
        }
    }

    private func pushTracksForAlbum(_ album: Album) async {
        guard let database, let interfaceController else { return }
        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE album_id = ?
                        ORDER BY COALESCE(disc_number, 1) ASC, COALESCE(track_number, 0) ASC, title COLLATE NOCASE ASC
                        """,
                    arguments: [album.id.uuidString]
                )
            }

            let sections = buildPlayableTrackSections(
                tracks: tracks,
                maxItems: maxItems,
                maxSections: maxSections,
                trackSubtitle: { track in
                    let timeText = CarPlayMediaHelpers.formatTrackTime(track.duration)
                    return timeText.isEmpty ? track.artistName : "\(track.artistName) • \(timeText)"
                }
            )

            let list = CPListTemplate(title: album.title, sections: sections)
            list.emptyViewTitleVariants = ["此專輯尚無歌曲"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    // MARK: - Tab 3: 播放清單 (Uses @playlists AppDatabase API)

    public func refreshPlaylistsTab() async {
        guard let playlistsTemplate else { return }
        guard let database else {
            playlistsTemplate.updateSections([])
            return
        }

        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let userPlaylists = try await database.fetchAllPlaylists()
            let smartPlaylists = try await database.dbWriter.read { db in
                try SmartPlaylistRule.fetchAll(
                    db,
                    sql: "SELECT * FROM smart_playlists ORDER BY name COLLATE NOCASE ASC LIMIT ?",
                    arguments: [maxItems]
                )
            }

            if userPlaylists.isEmpty && smartPlaylists.isEmpty {
                let hintItem = CPListItem(
                    text: "尚無播放清單",
                    detailText: "請在 iPhone 的 Olein Player 中建立或儲存播放清單"
                )
                hintItem.setImage(UIImage(systemName: "plus.circle"))
                hintItem.isEnabled = false
                let section = CPListSection(items: [hintItem], header: "提示", sectionIndexTitle: nil)
                playlistsTemplate.updateSections([section])
                return
            }

            var sections: [CPListSection] = []
            var remainingItems = maxItems

            if !userPlaylists.isEmpty && remainingItems > 0 {
                let cappedUser = Array(userPlaylists.prefix(remainingItems))
                let userItems = cappedUser.map { playlist in
                    let durationText = CarPlayMediaHelpers.formatDuration(playlist.totalDuration)
                    let detail: String
                    if playlist.trackCount == 0 {
                        detail = "尚無歌曲"
                    } else if durationText.isEmpty {
                        detail = "\(playlist.trackCount) 首歌曲"
                    } else {
                        detail = "\(playlist.trackCount) 首 • \(durationText)"
                    }
                    let item = CPListItem(text: playlist.name, detailText: detail)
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
                remainingItems -= userItems.count
                sections.append(CPListSection(items: userItems, header: "我的播放清單", sectionIndexTitle: nil))
            }

            if !smartPlaylists.isEmpty && remainingItems > 0 && sections.count < maxSections {
                let cappedSmart = Array(smartPlaylists.prefix(remainingItems))
                let smartItems = cappedSmart.map { rule in
                    let item = CPListItem(text: rule.name, detailText: "智慧播放清單")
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
                sections.append(CPListSection(items: smartItems, header: "智慧播放清單", sectionIndexTitle: nil))
            }

            playlistsTemplate.updateSections(capSections(sections, maxItems: maxItems, maxSections: maxSections))
        } catch {
            playlistsTemplate.updateSections([])
        }
    }

    private func pushTracksForPlaylist(_ playlist: Playlist) async {
        guard let database, let interfaceController else { return }
        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let tracks = try await database.fetchTracks(inPlaylist: playlist.id)
            let sections = buildPlayableTrackSections(tracks: tracks, maxItems: maxItems, maxSections: maxSections)
            let list = CPListTemplate(title: playlist.name, sections: sections)
            list.emptyViewTitleVariants = ["播放清單是空的"]
            list.emptyViewSubtitleVariants = ["請在 iPhone 的 Olein Player 加入歌曲至此清單"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func pushTracksForSmartPlaylist(_ rule: SmartPlaylistRule) async {
        guard let database, let interfaceController else { return }
        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let tracks = try await database.dbWriter.read { db in
                try SmartPlaylistQueryBuilder.fetchTracks(for: rule, in: db)
            }
            let sections = buildPlayableTrackSections(tracks: tracks, maxItems: maxItems, maxSections: maxSections)
            let list = CPListTemplate(title: rule.name, sections: sections)
            list.emptyViewTitleVariants = ["尚無符合條件的歌曲"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    // MARK: - Tab 4: 歌手 (Artists with In-Place Pagination -> Albums & Songs)

    public func refreshArtistsTab(page requestedPage: Int = 0) async {
        guard let artistsTemplate else { return }
        guard let database else {
            artistsTemplate.updateSections([])
            return
        }

        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let totalCount = try await database.dbWriter.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM artists") ?? 0
            }

            guard totalCount > 0 else {
                artistsPage = 0
                artistsTemplate.updateSections([])
                return
            }

            let paging = paginationParameters(totalCount: totalCount, requestedPage: requestedPage, maxItems: maxItems)
            artistsPage = paging.page

            let artists = try await database.dbWriter.read { db in
                try Artist.fetchAll(
                    db,
                    sql: "SELECT * FROM artists ORDER BY name COLLATE NOCASE ASC LIMIT ? OFFSET ?",
                    arguments: [paging.fetchLimit, paging.offset]
                )
            }

            var items: [CPListItem] = []

            if paging.hasPrev {
                items.append(makeNavigationItem(title: "← 上一頁", detail: "返回較前歌手") { [weak self] in
                    await self?.refreshArtistsTab(page: paging.page - 1)
                })
            }

            for artist in artists {
                let detail = "\(artist.albumCount) 張專輯 • \(artist.trackCount) 首歌曲"
                let item = CPListItem(text: artist.name, detailText: detail)
                item.accessoryType = .disclosureIndicator
                loadArtworkThumbnail(
                    albumHash: artist.artworkHash,
                    placeholderSystemName: "music.mic",
                    into: item
                )
                item.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.pushDetailForArtist(artist)
                        completion()
                    }
                }
                items.append(item)
            }

            if paging.hasNext {
                let shownEnd = paging.offset + artists.count
                items.append(makeNavigationItem(title: "下一頁 →", detail: "第 \(shownEnd + 1)–\(min(totalCount, shownEnd + paging.pageSize)) / 共 \(totalCount) 位") { [weak self] in
                    await self?.refreshArtistsTab(page: paging.page + 1)
                })
            }

            let header = totalCount > maxItems
                ? "歌手 (\(paging.offset + 1)–\(paging.offset + artists.count) / \(totalCount))"
                : nil
            let section = CPListSection(items: items, header: header, sectionIndexTitle: nil)
            artistsTemplate.updateSections(capSections([section], maxItems: maxItems, maxSections: maxSections))
        } catch {
            artistsTemplate.updateSections([])
        }
    }

    private func pushDetailForArtist(_ artist: Artist) async {
        guard let database, let interfaceController else { return }
        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let (albums, tracks) = try await database.dbWriter.read { db in
                let artistAlbums = try Album.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM albums
                        WHERE artist_id = ? OR album_artist = ? COLLATE NOCASE
                        ORDER BY COALESCE(year, 0) DESC, title COLLATE NOCASE ASC
                        LIMIT ?
                        """,
                    arguments: [artist.id.uuidString, artist.name, min(20, maxItems)]
                )
                let artistTracks = try Track.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM tracks
                        WHERE artist_id = ? OR artist = ? COLLATE NOCASE OR album_artist = ? COLLATE NOCASE
                        ORDER BY COALESCE(album, '') COLLATE NOCASE ASC, COALESCE(disc_number, 1) ASC, COALESCE(track_number, 0) ASC, title COLLATE NOCASE ASC
                        """,
                    arguments: [artist.id.uuidString, artist.name, artist.name]
                )
                return (artistAlbums, artistTracks)
            }

            var sections: [CPListSection] = []
            var remainingItems = maxItems

            if !tracks.isEmpty && remainingItems > 0 {
                let shuffleAction = CPListItem(
                    text: "隨機播放",
                    detailText: "隨機播放 \(tracks.count) 首歌曲"
                )
                shuffleAction.setImage(UIImage(systemName: "shuffle"))
                shuffleAction.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        let randomStart = Int.random(in: 0..<tracks.count)
                        await self?.startPlayback(tracks: tracks, startIndex: randomStart, shuffle: true)
                        completion()
                    }
                }
                remainingItems -= 1

                var actionItems: [CPListItem] = [shuffleAction]
                if remainingItems > 0 {
                    let playAllAction = CPListItem(
                        text: "播放全部",
                        detailText: "依序播放 \(tracks.count) 首歌曲"
                    )
                    playAllAction.setImage(UIImage(systemName: "play.fill"))
                    playAllAction.handler = { [weak self] _, completion in
                        Task { @MainActor [weak self] in
                            await self?.startPlayback(tracks: tracks, startIndex: 0, shuffle: false)
                            completion()
                        }
                    }
                    actionItems.append(playAllAction)
                    remainingItems -= 1
                }
                sections.append(CPListSection(items: actionItems, header: nil, sectionIndexTitle: nil))
            }

            if !albums.isEmpty && remainingItems > 0 && maxSections >= 2 {
                // Leave room for at least a few songs when both albums and songs exist.
                let albumBudget = tracks.isEmpty
                    ? remainingItems
                    : min(albums.count, max(1, min(10, remainingItems / 2)))
                let albumItems = Array(albums.prefix(albumBudget)).map { album in
                    let detail = album.trackCount > 0 ? "\(album.trackCount) 首歌曲" : album.albumArtist
                    let item = CPListItem(text: album.title, detailText: detail)
                    item.accessoryType = .disclosureIndicator
                    loadArtworkThumbnail(
                        albumHash: album.artworkHash,
                        placeholderSystemName: "square.stack.fill",
                        into: item
                    )
                    item.handler = { [weak self] _, completion in
                        Task { @MainActor [weak self] in
                            await self?.pushTracksForAlbum(album)
                            completion()
                        }
                    }
                    return item
                }
                remainingItems -= albumItems.count
                sections.append(CPListSection(items: albumItems, header: "專輯", sectionIndexTitle: nil))
            }

            if !tracks.isEmpty && remainingItems > 0 {
                let cappedTracks = Array(tracks.prefix(remainingItems))
                let trackItems = cappedTracks.enumerated().map { index, track in
                    makeTrackItem(track, queueTracks: tracks, startIndex: index)
                }
                sections.append(CPListSection(items: trackItems, header: "歌曲", sectionIndexTitle: nil))
            }

            let list = CPListTemplate(
                title: artist.name,
                sections: capSections(sections, maxItems: maxItems, maxSections: maxSections)
            )
            list.emptyViewTitleVariants = ["尚無歌曲或專輯"]
            _ = try await interfaceController.pushTemplate(list, animated: true)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    // MARK: - Optional Tab 5: 歌曲 (Shown when `maximumTabCount >= 5`)

    public func refreshSongsTab(page requestedPage: Int = 0) async {
        guard let songsTemplate else { return }
        guard let database else {
            songsTemplate.updateSections([])
            return
        }

        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        do {
            let totalCount = try await database.dbWriter.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM tracks") ?? 0
            }

            guard totalCount > 0 else {
                songsPage = 0
                songsTemplate.updateSections([])
                return
            }

            let reserveShuffleRow = (maxItems >= 2) ? 1 : 0
            let paging = paginationParameters(
                totalCount: totalCount,
                requestedPage: requestedPage,
                maxItems: maxItems,
                leadingReserved: reserveShuffleRow
            )
            songsPage = paging.page

            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(
                    db,
                    sql: "SELECT * FROM tracks ORDER BY title COLLATE NOCASE ASC LIMIT ? OFFSET ?",
                    arguments: [paging.fetchLimit, paging.offset]
                )
            }

            var items: [CPListItem] = []

            if reserveShuffleRow > 0 {
                let shuffleAll = CPListItem(text: "隨機播放全部", detailText: "共 \(totalCount) 首歌曲")
                shuffleAll.setImage(UIImage(systemName: "shuffle"))
                shuffleAll.handler = { [weak self] _, completion in
                    Task { @MainActor [weak self] in
                        await self?.playRandomLibraryMix()
                        completion()
                    }
                }
                items.append(shuffleAll)
            }

            if paging.hasPrev {
                items.append(makeNavigationItem(title: "← 上一頁", detail: "返回較前歌曲") { [weak self] in
                    await self?.refreshSongsTab(page: paging.page - 1)
                })
            }

            for (index, track) in tracks.enumerated() {
                items.append(makeTrackItem(track, queueTracks: tracks, startIndex: index))
            }

            if paging.hasNext {
                let shownEnd = paging.offset + tracks.count
                items.append(makeNavigationItem(title: "下一頁 →", detail: "第 \(shownEnd + 1)–\(min(totalCount, shownEnd + paging.pageSize)) / 共 \(totalCount) 首") { [weak self] in
                    await self?.refreshSongsTab(page: paging.page + 1)
                })
            }

            let header = totalCount > maxItems
                ? "歌曲 (\(paging.offset + 1)–\(paging.offset + tracks.count) / \(totalCount))"
                : nil
            let section = CPListSection(items: items, header: header, sectionIndexTitle: nil)
            songsTemplate.updateSections(capSections([section], maxItems: maxItems, maxSections: maxSections))
        } catch {
            songsTemplate.updateSections([])
        }
    }

    // MARK: - Offline Tracks Screen (Reached from Home)

    private func pushOfflineTracksList() async {
        guard let interfaceController else { return }
        let maxItems = max(1, CPListTemplate.maximumItemCount)
        let maxSections = max(1, CPListTemplate.maximumSectionCount)

        let tracks = await CarPlayMediaHelpers.fetchOfflineTracks(
            database: database,
            offlineCacheManager: offlineCacheManager,
            limit: maxItems
        )

        let sections = buildPlayableTrackSections(tracks: tracks, maxItems: maxItems, maxSections: maxSections)
        let list = CPListTemplate(title: "離線快取", sections: sections)
        list.emptyViewTitleVariants = ["尚無離線快取歌曲"]
        list.emptyViewSubtitleVariants = ["已下載或快取的歌曲可在無網路環境下離線播放"]
        _ = try? await interfaceController.pushTemplate(list, animated: true)
    }

    // MARK: - Shared Builders & Pagination Helpers

    private struct PaginationSlice {
        let page: Int
        let offset: Int
        let fetchLimit: Int
        let pageSize: Int
        let hasPrev: Bool
        let hasNext: Bool
    }

    private func paginationParameters(
        totalCount: Int,
        requestedPage: Int,
        maxItems: Int,
        leadingReserved: Int = 0
    ) -> PaginationSlice {
        let usableMax = max(1, maxItems - leadingReserved)
        guard totalCount > usableMax else {
            return PaginationSlice(
                page: 0,
                offset: 0,
                fetchLimit: totalCount,
                pageSize: usableMax,
                hasPrev: false,
                hasNext: false
            )
        }
        let pageSize = max(1, usableMax - 2)
        let maxPage = max(0, (totalCount - 1) / pageSize)
        let page = min(max(0, requestedPage), maxPage)
        let offset = page * pageSize
        let fetchLimit = min(pageSize, totalCount - offset)
        let hasPrev = page > 0
        let hasNext = offset + fetchLimit < totalCount
        return PaginationSlice(
            page: page,
            offset: offset,
            fetchLimit: fetchLimit,
            pageSize: pageSize,
            hasPrev: hasPrev,
            hasNext: hasNext
        )
    }

    private func buildPlayableTrackSections(
        tracks: [Track],
        maxItems: Int,
        maxSections: Int,
        trackSubtitle: ((Track) -> String)? = nil
    ) -> [CPListSection] {
        guard !tracks.isEmpty else { return [] }

        var actionItems: [CPListItem] = []
        if maxItems >= 2 {
            let playAll = CPListItem(text: "播放全部", detailText: "依序播放 \(tracks.count) 首歌曲")
            playAll.setImage(UIImage(systemName: "play.fill"))
            playAll.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    await self?.startPlayback(tracks: tracks, startIndex: 0, shuffle: false)
                    completion()
                }
            }
            actionItems.append(playAll)
        }
        if maxItems >= 3 {
            let shufflePlay = CPListItem(text: "隨機播放", detailText: "隨機播放 \(tracks.count) 首歌曲")
            shufflePlay.setImage(UIImage(systemName: "shuffle"))
            shufflePlay.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    let randomStart = Int.random(in: 0..<tracks.count)
                    await self?.startPlayback(tracks: tracks, startIndex: randomStart, shuffle: true)
                    completion()
                }
            }
            actionItems.append(shufflePlay)
        }

        let remainingTrackSlots = max(0, maxItems - actionItems.count)
        let cappedTracks = Array(tracks.prefix(remainingTrackSlots))
        let trackItems = cappedTracks.enumerated().map { index, track in
            makeTrackItem(
                track,
                queueTracks: tracks,
                startIndex: index,
                detailOverride: trackSubtitle?(track)
            )
        }

        if maxSections >= 2 && !actionItems.isEmpty && !trackItems.isEmpty {
            let header = tracks.count > cappedTracks.count
                ? "歌曲（顯示前 \(cappedTracks.count) / 共 \(tracks.count) 首）"
                : "歌曲"
            return [
                CPListSection(items: actionItems, header: nil, sectionIndexTitle: nil),
                CPListSection(items: trackItems, header: header, sectionIndexTitle: nil)
            ]
        }

        return [CPListSection(items: actionItems + trackItems, header: nil, sectionIndexTitle: nil)]
    }

    private func capSections(_ sections: [CPListSection], maxItems: Int, maxSections: Int) -> [CPListSection] {
        var result: [CPListSection] = []
        var usedItems = 0

        for section in sections.prefix(max(1, maxSections)) {
            let remaining = maxItems - usedItems
            guard remaining > 0 else { break }
            let listItems = section.items
            if listItems.count <= remaining {
                result.append(section)
                usedItems += listItems.count
            } else {
                let trimmed = Array(listItems.prefix(remaining))
                result.append(CPListSection(items: trimmed, header: section.header, sectionIndexTitle: section.sectionIndexTitle))
                usedItems += trimmed.count
                break
            }
        }
        return result
    }

    private func makeNavigationItem(
        title: String,
        detail: String,
        action: @escaping @MainActor () async -> Void
    ) -> CPListItem {
        let item = CPListItem(text: title, detailText: detail)
        item.accessoryType = .disclosureIndicator
        item.setImage(UIImage(systemName: "ellipsis.circle"))
        item.handler = { _, completion in
            Task { @MainActor in
                await action()
                completion()
            }
        }
        return item
    }

    private func makeTrackItem(
        _ track: Track,
        queueTracks: [Track],
        startIndex: Int,
        detailOverride: String? = nil
    ) -> CPListItem {
        let detail = detailOverride ?? (track.albumTitle.map { "\(track.artistName) • \($0)" } ?? track.artistName)
        let item = CPListItem(text: track.title, detailText: detail)
        item.isPlaying = (playerEngine?.currentTrack?.id == track.id)
        loadArtworkThumbnail(
            albumHash: track.artworkHash,
            placeholderSystemName: "music.note",
            into: item
        )
        item.handler = { [weak self] _, completion in
            Task { @MainActor [weak self] in
                await self?.startPlayback(tracks: queueTracks, startIndex: startIndex, shuffle: nil)
                completion()
            }
        }
        return item
    }

    private func loadArtworkThumbnail(
        albumHash: String?,
        placeholderSystemName: String,
        into item: CPListItem
    ) {
        CarPlayMediaHelpers.loadThumbnail(
            albumHash: albumHash,
            artworkCache: artworkCache,
            placeholderSystemName: placeholderSystemName,
            into: item
        )
    }

    private func playQueryMix(sql: String, limit: Int, shuffle: Bool) async {
        guard let database else { return }
        do {
            let tracks = try await database.dbWriter.read { db in
                try Track.fetchAll(db, sql: sql, arguments: [limit])
            }
            guard !tracks.isEmpty else { return }
            let startIndex = shuffle ? Int.random(in: 0..<tracks.count) : 0
            await startPlayback(tracks: tracks, startIndex: startIndex, shuffle: shuffle)
        } catch {
            presentPlaybackErrorAlert(message: error.localizedDescription)
        }
    }

    private func playRandomLibraryMix() async {
        await playQueryMix(
            sql: "SELECT * FROM tracks ORDER BY RANDOM() LIMIT ?",
            limit: Self.randomMixLimit,
            shuffle: true
        )
    }

    private func startPlayback(tracks: [Track], startIndex: Int, shuffle: Bool?) async {
        guard let playerEngine, !tracks.isEmpty else { return }
        let clampedStart = min(max(0, startIndex), tracks.count - 1)
        playerEngine.queue.setQueue(tracks, startIndex: clampedStart, resetPlaybackModes: true)
        if shuffle == true {
            playerEngine.queue.setShuffleMode(.queue)
        }
        await playerEngine.play(tracks: nil, startIndex: 0)
        nowPlayingBridge?.syncPlaybackModesNow()

        if case .error(let message) = playerEngine.playbackState {
            await nowPlayingBridge?.handlePlaybackFailure(message: message)
            return
        }

        await nowPlayingBridge?.pushNowPlayingIfNeeded()
    }

    private func presentPlaybackErrorAlert(message: String) {
        guard let interfaceController else { return }
        let okAction = CPAlertAction(title: "確定", style: .default) { [weak interfaceController] _ in
            interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        let alert = CPAlertTemplate(titleVariants: [message], actions: [okAction])
        interfaceController.presentTemplate(alert, animated: true, completion: nil)
    }
}

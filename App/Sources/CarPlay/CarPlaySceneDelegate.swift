import AudioEngine
import CarPlay
import Core
import Indexer
import UIKit

/// Shared dependency container that `SymfoniumApp` populates on launch so
/// `CarPlaySceneDelegate` has immediate access to the live database, audio engine,
/// offline cache, and artwork cache.
@MainActor
public final class CarPlayDependencies {
    public static let shared = CarPlayDependencies()

    public private(set) var database: AppDatabase?
    public private(set) var playerEngine: AudioPlayerEngine?
    public private(set) var offlineCacheManager: OfflineCacheManager?
    public private(set) var artworkCache: ArtworkCache?

    private init() {}

    public func configure(
        database: AppDatabase,
        playerEngine: AudioPlayerEngine,
        offlineCacheManager: OfflineCacheManager,
        artworkCache: ArtworkCache = ArtworkCache()
    ) {
        self.database = database
        self.playerEngine = playerEngine
        self.offlineCacheManager = offlineCacheManager
        self.artworkCache = artworkCache
    }
}

/// CarPlay application scene delegate registered under `CPTemplateApplicationSceneSessionRoleApplication`
/// in `Info.plist`. Manages the Spotify-style root `CPTabBarTemplate` and `CPNowPlayingTemplate.shared`.
@MainActor
public final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?
    private var tabBuilder: CarPlayTabBuilder?
    private var nowPlayingBridge: CarPlayNowPlayingBridge?

    public override init() {
        super.init()
    }

    // MARK: - CPTemplateApplicationSceneDelegate

    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        self.interfaceController = interfaceController

        let deps = CarPlayDependencies.shared
        AppLogger.shared.info(
            "CarPlay",
            "Scene connected (maxTabs=\(CPTabBarTemplate.maximumTabCount), maxItems=\(CPListTemplate.maximumItemCount), maxSections=\(CPListTemplate.maximumSectionCount), hasDB=\(deps.database != nil), hasEngine=\(deps.playerEngine != nil))"
        )
        let artworkCache = deps.artworkCache ?? ArtworkCache()
        let offlineCacheManager = deps.offlineCacheManager ?? OfflineCacheManager()

        let nowPlayingBridge = CarPlayNowPlayingBridge(
            database: deps.database,
            playerEngine: deps.playerEngine,
            offlineCacheManager: offlineCacheManager,
            artworkCache: artworkCache
        )
        nowPlayingBridge.attach(to: interfaceController)
        self.nowPlayingBridge = nowPlayingBridge

        let tabBuilder = CarPlayTabBuilder(
            database: deps.database,
            playerEngine: deps.playerEngine,
            offlineCacheManager: offlineCacheManager,
            artworkCache: artworkCache,
            nowPlayingBridge: nowPlayingBridge
        )
        self.tabBuilder = tabBuilder

        let rootTemplate = tabBuilder.buildRootTabBar(interfaceController: interfaceController)
        interfaceController.setRootTemplate(rootTemplate, animated: true, completion: nil)

        Task { @MainActor [weak tabBuilder] in
            await tabBuilder?.refreshAllTabs()
        }
    }

    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        AppLogger.shared.info("CarPlay", "Scene disconnected")
        nowPlayingBridge?.detach()
        nowPlayingBridge = nil
        tabBuilder = nil
        self.interfaceController = nil
    }
}

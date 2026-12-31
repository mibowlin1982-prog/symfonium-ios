# Olien Player — Round 2 Swarm Rules (READ FIRST)

Project root: `C:\Users\jimmy.cc.lin\.gemini\antigravity\scratch\symfonium-ios` (also read `AGENTS.md`, `.agents/skills/*/SKILL.md`).
GitHub: `mibowlin1982-prog/symfonium-ios` (main). CI = `.github/workflows/build-ipa.yml` on macos-latest. **There is NO Swift compiler on this Windows host**; CI is the only compiler. Only `@ci-integrator` pushes to GitHub / triggers CI. Authors just edit local files and post `[done]` to `@ci-integrator`.

## User's 4 reported problems (this round)
1. Screen ratio/resolution wrong on the user's **iPhone 17 Pro** (402x874 pt, 1206x2622 px, Dynamic Island, safe-area top ~62pt / bottom ~34pt). Root cause is almost certainly a missing launch-screen config (app runs letterboxed in legacy mode). All UI must be safe-area aware and adapt to 402pt width (no hard-coded 375/390 widths; use GeometryReader/relative sizing).
2. **Music cannot play.** Must work end to end: add WebDAV server (user's real case: host `111.185.72.10`, port `5006` HTTPS, Synology self-signed cert, folder `music`) -> scan -> library shows albums -> tap -> audio plays (also lock screen/background).
3. UI far too simple. Must follow the user's 12 Symfonium screenshots (below).
4. App renamed **Olien Player** (display name, home-screen name, in-app texts, IPA name). App icon: cartoon panda.

## Screenshots (view them with read_file; folder `C:\Users\jimmy.cc.lin\.gemini\antigravity\brain\ed601c0e-3522-497f-96fe-652beba41075\.user_uploaded\`)
- `media_1798677220713_71874336.jpg` WebDAV source edit form (display name, IP/hostname, port, 媒體庫 folder list with 音樂/有聲書 chip, 新增資料夾)
- `media_1798677230531_13f48626.jpg` 管理媒體源 list (+ 加入媒體源)
- `media_1798677240557_8bacdeda.jpg` 設定 hub (介面/播放/離線快取及下載/Android Auto->CarPlay/進階; 雜項: 管理媒體源/同步管理器/管理儲存空間/備份&還原/翻譯)
- `media_1798677257228_360a891a.jpg` Home top (logo, top pill bar: filter/cast/search/settings; 最近新增的專輯 4x2 grid; 6 quick buttons 歌曲混音/專輯混音/時代混音/網路電台/佇列/媒體庫; 繼續收聽; floating pink mini-player; bottom tab bar 5 icons)
- `media_1798677265668_5fe6fccd.jpg` Home mid (上次播放的專輯, 重新探索專輯)
- `media_1798677276521_99b050f4.jpg` Home bottom (最愛的歌曲 list w/ duration+heart, 最常播放的專輯 list)
- `media_1798677284216_a9028a18.jpg` 所有專輯 grid (header action row: play/shuffle/ +queue next/ +queue end/ mix; sort row 加入日期 + filter/grid/select/search icons; 3-col grid, heart badge)
- `media_1798677291249_a1a27f60.jpg` Now Playing (collapse chevron, 正在播放 2/18 pill, cast, overflow; big rounded artwork; seek bar; elapsed | 播放速度：1x | total; title/album/artist; big play button + prev/next; bottom row shuffle/heart/lyrics/sleep timer/DSP sparkle/repeat; artwork-derived warm gradient background)
- `media_1798677302581_d1740dc7.jpg` 介面設定; `media_1798677309301_981ee51c.jpg` 播放設定; `media_1798677316676_a808f88c.jpg` 離線、快取及下載; `media_1798677339797_fefe498f.jpg` 設定 misc/關於
Bottom tab bar (5): 首頁, 專輯, 演出者(artists), 歌曲, 佇列. Language: Traditional Chinese (zh-Hant) UI strings. Look: Material-3-like soft light-blue surfaces (#F7F9FF bg, #E6EBF5 cards, rounded 28pt), dynamic artwork accent color, large bold section titles.

## Shared API contract (owned by `@playback-wiring`, everyone else codes against it; additive changes only)
File `App/Sources/Features/Environment/AppEnvironment.swift`:
```swift
@MainActor @Observable public final class AppEnvironment {
  public let database: AppDatabase
  public let playerEngine: AudioPlayerEngine
  public let themeEngine: SymfoniumThemeEngine
  public private(set) var servers: [ServerProfile]
  public private(set) var scanStates: [UUID: ScanState]     // enum ScanState { idle, scanning(done:Int,total:Int?), finished(added:Int), failed(String) }
  public func saveServer(_ p: ServerProfile, credentials: ServerCredentials?) async throws   // persists DB + Keychain, then triggers scan
  public func deleteServer(id: UUID) async
  public func testConnection(_ p: ServerProfile, credentials: ServerCredentials?) async throws -> ServerCapabilities
  public func rescan(serverID: UUID) async
  public func play(tracks: [Track], startIndex: Int) async
  public func artworkURL(for track: Track, size: ArtworkSize) async -> URL?   // cached thumb file URL
}
```
Injected with `.environment(env)` at the root; views use `@Environment(AppEnvironment.self) private var env`. Read real Core models (`Track`, `Album`, `Artist`, `ServerProfile`, `AppDatabase`) before using fields — do not invent properties.

## File ownership (never edit files you do not own; ask the owner on the board)
- `@branding-icon`: `project.yml`, `App/Resources/Info.plist`, `App/Resources/Assets.xcassets/**`, `.github/workflows/build-ipa.yml`, `Package.swift` (only if needed), strings for app name.
- `@playback-wiring`: `App/Sources/SymfoniumApp.swift`, `App/Sources/Features/Environment/**`, `App/Sources/AudioEngine/**`, `App/Sources/RemoteProviders/**`, `App/Sources/Indexer/**`, `App/Sources/Core/**`, `App/Sources/Casting/**`, existing tests under `App/Tests/**` it breaks.
- `@shell-home`: `App/Sources/Features/RootTabView.swift`, `App/Sources/Features/Home/**`, `App/Sources/Features/Theme/**`, new `App/Sources/Features/Components/**` (shared components: TopActionBar, AlbumCard, SectionHeader, MiniPlayerBar host).
- `@library-views`: `App/Sources/Features/Library/**` (Albums/Artists/Songs/Queue tabs, album & artist detail, FolderBrowser, Search, FilterChips).
- `@now-playing`: `App/Sources/Features/Player/**` (NowPlayingView, MiniPlayerBar, QueueSheet, LyricsView, EQSheet, SleepTimer).
- `@settings-sources`: `App/Sources/Features/Settings/**` (SettingsHub, ManageSources, SourceEditForm, SyncManager, Storage, BackupRestore, InterfaceSettings, PlaybackSettings, OfflineCache, About).
- `@ci-integrator`: pushing, CI, fixing compile errors by routing to owners (may directly fix a trivial compile error in any file after telling the owner on the board).

## Swift 6 / CI pitfalls already hit in this project (avoid them!)
- Strict concurrency (swift-tools 6.0): never capture a mutable `var` in `@Sendable`/`withLock`/`Task.detached` closures — copy to a `let` first. No `await` inside `??` autoclosures. Non-Sendable types (UnsafePointer, DispatchWorkItem, GCK*) need wrappers / `nonisolated(unsafe)`.
- `deinit` of `@MainActor` classes can't touch main-actor state; mark such props `nonisolated(unsafe)`.
- SPM target names must not equal Apple frameworks (our CarPlay target is `SymfoniumCarPlay`).
- `Keychain` is unavailable in unsigned xctest (-34018): tests must use `ServerCredentialStoring` test doubles.
- Package tests run via `xcodebuild test -scheme SymfoniumPlayer-Package`; the app via XcodeGen `project.yml` (scheme `SymfoniumIOS`). Every new file must be inside an existing SPM target path (`App/Sources/<Target>`) or `App/Sources/SymfoniumApp.swift`.
- Unit tests under `App/Tests/*` must compile; update/delete tests broken by your refactors.
- Use only APIs that exist on iOS 18 SDK / Xcode 26. Prefer `@Observable`, `NavigationStack`, `TabView`, `.safeAreaInset`. No third-party UI libs.
- Keep each file < ~600 lines; split views into small structs to keep CI compile time sane.

## Done = post `@ci-integrator [done] <files changed + notes>`; blockers go to `@coordinator`.

# AGENTS.md — Symfonium-Style iOS Music Player (WebDAV / SMB / FTP + CarPlay & Chromecast)

## 1. Project Mission & Product Positioning

Build a native iOS lossless music player in **Swift 6 + SwiftUI** inspired by **Symfonium (Android)**, designed for personal NAS (**primary target: Synology DS223 running DSM 7.x**) and remote file-server streaming with a local-first library experience, plus **CarPlay** and **Chromecast** support.

### Core Requirements
1. **Symfonium-Inspired UX & Playback**:
   - Adaptive dynamic theming derived from the currently playing album artwork.
   - Customizable Now Playing screen (compact/expanded controls, audio format/bitrate/sample-rate pill, quick toggles for EQ/DSP, Lyrics, Queue, Favorite, AirPlay, Chromecast).
   - Persistent gesture-enabled Mini-Player (swipe left/right to skip, tap/drag to expand).
   - Rich library browsing: Home (Recently Played, Recently Added, Most Played, Random Mix), Albums, Artists (Album Artist vs. Track Artist), Genres, Direct Remote Folders, Playlists, and rule-based Smart Playlists.
   - True **Gapless Playback**, 10-band EQ + ReplayGain, synced `.lrc` lyrics, drag-to-reorder Up Next queue, and Offline Cache / Download manager.
2. **Multi-Protocol Remote File Access (Synology DS223 Optimized)**:
   - **WebDAV** (Synology WebDAV Server default ports `5005` HTTP / `5006` HTTPS, Basic/Digest Auth, `PROPFIND` directory listing, HTTP `Range` byte-streaming).
   - **SMB2 / SMB3** (LAN/VPN NAS shares via `AMSMB2` / `libsmb2` on port `445`, supporting LAN IP & `.local` mDNS, random-access file reading).
   - **FTP / FTPS** (Passive mode on port `21` + DSM passive data range `55536–55567`, `MLSD`/`LIST` directory parsing, `REST` offset streaming).
   - **Dual-Endpoint Switching**: Each `ServerProfile` MUST support an optional **Primary (LAN IP)** + **Fallback (DDNS / VPN / External)** host so iPhone seamlessly switches between home Wi-Fi (avoiding router NAT Loopback failures) and cellular/external networks.
   - All protocols MUST conform to a single `RemoteMediaProvider` Swift protocol so the audio engine, indexer, Cast proxy, and UI remain 100% protocol-agnostic.
3. **CarPlay & Chromecast Output**:
   - **Chromecast (Google Cast)**: Cast audio & queue from **WebDAV, SMB, FTP, or Offline Cache** to Chromecast / Google TV / Cast-enabled speakers via `GoogleCastDynamic` SDK + an embedded lightweight **LAN HTTP Proxy (`CastLocalStreamProxy`)** so authenticated/SMB/FTP sources stream cleanly with seeking and album artwork.
   - **CarPlay Audio**: Native `CarPlay.framework` template UI (`CPTabBarTemplate`, `CPListTemplate`, `CPNowPlayingTemplate`) for browsing Recently Played, Albums, Playlists, and Offline Cache on vehicle displays, with a clean entitlement-gated build setup so non-CarPlay sideload builds continue to install without signing failures.

---

## 2. Target Environment & Tech Stack

| Layer | Technology / Library | Notes |
| :--- | :--- | :--- |
| **Platform** | iOS 18.0+ (iPhone primary) | Swift 6 strict concurrency (`Sendable`, `actor`) |
| **UI Framework** | SwiftUI + Observation (`@Observable`) | Native fluid animations, matched geometry, Dynamic Island / Lock Screen support |
| **Audio Engine** | `AVAudioEngine` + `SFBAudioEngine` | Lossless decoding (FLAC, ALAC, WAV, AIFF, MP3, AAC, Opus, Ogg), gapless queue, `AVAudioUnitEQ` |
| **WebDAV Client** | Native `URLSession` + `XMLParser` | Zero third-party bloat; full control over `PROPFIND`, `Range`, and per-host DSM self-signed TLS trust |
| **SMB Client** | `AMSMB2` (SPM) | Async/await wrapper for `libsmb2` (dynamic link required if distributing on App Store due to LGPL v2.1) |
| **FTP Client** | `FileProvider` (`FTPFileProvider`) or `Network.framework` | Passive mode FTP/FTPS with `OPTS UTF8 ON`, `SIZE`, and `REST` byte-offset streaming |
| **Chromecast** | `google-cast-ios-sdk` (`GoogleCastDynamic` SPM, v4.8.6+) + `Network.framework` (`NWListener`) | Official SPM package + local HTTP Range proxy bridging WebDAV/SMB/FTP to Cast receivers |
| **CarPlay** | `CarPlay.framework` (`CPTemplateApplicationSceneDelegate`) | Requires `com.apple.developer.carplay-audio` entitlement on real hardware; gated via build config |
| **Local Database** | `GRDB.swift` (SQLite + FTS5) | Fast indexing, complex Smart Playlist SQL filters, incremental sync |
| **Credential Storage** | iOS Keychain (`Security.framework`) | `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` — never store passwords in UserDefaults/SQLite |
| **Media Integration** | `AVAudioSession`, `MPNowPlayingInfoCenter`, `MPRemoteCommandCenter`, `AVRoutePickerView` | Background playback, Lock Screen controls, AirPlay 2 |

---

## 3. Workspace Architecture

Maintain clean modular boundaries using local Swift Packages or feature folders:

```text
App/
  Sources/
    Core/
      Models/            # Track, Album, Artist, Playlist, SmartPlaylistRule, ServerProfile
      Database/          # GRDB migrations, TrackDAO, SmartPlaylistQueryBuilder, FTS5
      Security/          # KeychainStore, PerHostTLSTrustPolicy
    RemoteProviders/
      Protocol/          # RemoteMediaProvider, RemoteFileEntry, RemoteByteStream, EndpointResolver
      WebDAV/            # WebDAVProvider, PropfindXMLParser
      SMB/               # SMBProvider (AMSMB2 wrapper)
      FTP/               # FTPProvider
    AudioEngine/
      Streaming/         # BufferedRemoteInputSource, RingBuffer, OfflineCacheManager
      Playback/          # AudioPlayerEngine, GaplessScheduler, PlaybackQueue
      DSP/               # EqualizerProcessor, ReplayGainProcessor
      System/            # AudioSessionCoordinator, NowPlayingBridge
    Casting/
      Chromecast/        # CastSessionCoordinator, CastQueueSync, CastDevicePickerView
      Proxy/             # CastLocalStreamProxy (NWListener HTTP/1.1 Range + Artwork server)
    CarPlay/
      CarPlaySceneDelegate.swift   # CPTemplateApplicationSceneDelegate
      CarPlayTabBuilder.swift      # Home, Library, Playlists, Offline tabs
      CarPlayNowPlayingBridge.swift
    Indexer/
      Scanner/           # IncrementalLibraryScanner (with Synology ignore rules)
      Metadata/          # HeaderOnlyTagReader (ID3v2, FLAC/Vorbis, MP4), ArtworkCache, LRCParser
    Features/
      Theme/             # ArtworkColorExtractor, SymfoniumThemeEngine
      Home/              # Customizable Home Dashboard
      Library/           # Albums, Artists, Folders, Search, FilterChips
      Player/            # NowPlayingView, MiniPlayerBar, QueueSheet, LyricsView, EQSheet
      Settings/          # ServerManagerView (with Synology DS223 preset), CacheSettings, AudioSettings
  Tests/
    RemoteProvidersTests/
    AudioEngineTests/
    CastingTests/
    IndexerTests/
.agents/
  skills/                # Specialized Antigravity Agent Skills (SKILL.md)
```

---

## 4. Non-Negotiable Engineering Rules

1. **Plan Before Coding**: For any new feature or milestone, ALWAYS produce an implementation plan listing affected files, protocol interfaces, and test cases before editing source code. Wait for user approval on architectural changes.
2. **Zero Full-File Downloads for Metadata or Seeking**:
   - Remote tag scanning MUST use byte-range reads (`readRange(offset:length:)`) to read headers/footers (first 64–256 KB + last 128 bytes for ID3v1/APE) rather than downloading entire FLAC/WAV files.
   - Audio playback MUST stream via a seekable read-ahead ring buffer + optional local disk cache so playback starts in `< 1s` and seeking works smoothly.
3. **Synology DS223 (DSM 7.x) Compatibility Rules**:
   - **System Directory Exclusions**: Scanner and Folder Browser MUST ignore Synology/macOS system entries by default: `@eaDir`, `#recycle`, `@SynoResource`, `@tmp`, `.DS_Store`, and `._*`.
   - **HDD Hibernation Tolerance**: DS223 hard drives may take 5–12 seconds to spin up from hibernation. Use `>= 15s` initial connect/read timeout with 1 automatic retry and surface a non-blocking `"Waking NAS..."` state in UI.
   - **Connection Pool Caps**: Cap concurrent scanner/metadata connections per server (`<= 4` for WebDAV/SMB, `<= 2` for FTP) to respect DSM per-IP connection limits and avoid starving active audio playback.
   - **QuickConnect Guard**: Warn immediately in Server Setup UI if a user enters a `quickconnect.to` URL for WebDAV/SMB/FTP (DSM WebDAV does not support QuickConnect; require LAN IP, DDNS, or VPN).
   - **UTF-8 / Unicode Normalization**: Normalize CJK (Traditional Chinese / Japanese) paths cleanly between NFC and NFD when matching sidecar `.lrc` lyrics and `cover.jpg` artwork.
4. **Chromecast Local Proxy & Security Rules**:
   - Bind `CastLocalStreamProxy` strictly to the active Wi-Fi LAN interface and start it **only** while a Cast session is active (stop immediately on session end to save battery).
   - Protect every proxied audio/artwork route with a random per-session bearer token in the URL path (`/stream/<sessionToken>/<trackID>.<ext>`) and reject requests with invalid tokens (`403 Forbidden`).
   - Declare `NSBonjourServices` (`_googlecast._tcp` and `_CC1AD845._googlecast._tcp` for the default receiver, or custom receiver ID) and `NSLocalNetworkUsageDescription` in `Info.plist`.
5. **CarPlay Compliance & Dual-Entitlement Rule**:
   - Use ONLY templates permitted for `com.apple.developer.carplay-audio` (`CPTabBarTemplate`, `CPListTemplate`, `CPGridTemplate`, `CPNowPlayingTemplate`, `CPAlertTemplate`).
   - **NEVER** display lyrics or force iPhone interaction on CarPlay screens; keep navigation hierarchy `<= 3` levels deep and always show cached/offline tracks when cellular signal drops.
   - Maintain two entitlements files (`App-Standard.entitlements` without CarPlay for free-account sideloading, and `App-CarPlay.entitlements` with `com.apple.developer.carplay-audio = true` for approved Apple Developer profiles & CarPlay Simulator).
6. **Strict Credential & Network Hygiene**:
   - NEVER hardcode NAS IPs, usernames, or passwords.
   - Store all server credentials exclusively in Keychain (`ThisDeviceOnly`).
   - NEVER set global `NSAllowsArbitraryLoads = true` in `Info.plist`; use `NSAllowsLocalNetworking = true` for LAN SMB/WebDAV/FTP/Chromecast and explicit per-host SHA-256 certificate pinning if the user opts to trust a self-signed DSM certificate on port `5006`.
7. **Audio Thread Safety**:
   - Never allocate memory, acquire Swift actors, or perform network I/O on the Core Audio render thread. Use lock-free or pre-allocated ring buffers between network prefetch tasks and audio decoding.
8. **Symfonium UI Fidelity**:
   - Never display raw filenames when valid metadata tags exist (except in Folder Browser mode).
   - Always display audio quality metadata cleanly (e.g., `FLAC • 24-bit / 96 kHz • 2840 kbps`).
   - Support dark mode natively with album-art-derived gradient backdrops that maintain WCAG AA (`>= 4.5:1`) text contrast.
9. **Verify Before Finishing**:
   - Every code change MUST compile cleanly (`xcodebuild` or `swift build` / `swift test` for pure Swift packages).
   - Never mark a phase complete without unit tests for protocol parsers, Synology directory filters, Cast HTTP Range proxy, tag readers, and queue/gapless state machines.

---

## 5. Phased Development Roadmap

Execute strictly one phase per Antigravity conversation to keep context sharp:

- **Phase 1 — Project Scaffold & Core Data Layer**: Initialize Xcode/SPM project, `Info.plist` (`UIBackgroundModes: audio`, `NSLocalNetworkUsageDescription`, `NSBonjourServices`), dual entitlements, KeychainStore, GRDB schema, and core models including dual-endpoint `ServerProfile`. (Invoke `/ios-architecture-setup`)
- **Phase 2 — Remote File Providers (WebDAV, SMB, FTP for Synology DS223)**: Implement `RemoteMediaProvider`, `EndpointResolver` (LAN/DDNS auto-fallback), WebDAV (`5005/5006` + `PROPFIND` + `Range`), SMB (`AMSMB2`), FTP (`21`/`PASV`/`REST`), and Server Management UI with Synology preset & connection diagnostics. (Invoke `/remote-protocol-adapter`)
- **Phase 3 — Lossless Audio Engine & Streaming Cache**: Build `BufferedRemoteInputSource`, `AVAudioEngine` / `SFBAudioEngine` playback, true gapless transitions, 10-band EQ, ReplayGain, and Lock Screen / AirPlay 2 controls. (Invoke `/lossless-audio-engine`)
- **Phase 4 — Library Indexer, Artwork & Lyrics**: Implement header-only remote tag extraction, Synology `@eaDir`/`#recycle` exclusions, embedded + folder artwork caching (`cover.jpg`/`folder.jpg`), `.lrc` synced lyrics parser, and Smart Playlists. (Invoke `/library-indexer-cache`)
- **Phase 5 — Symfonium-Style UI**: Build adaptive color theming, customizable Now Playing screen, swipe Mini-Player, Queue/Lyrics/EQ sheets, and Filterable Library/Folder views. (Invoke `/symfonium-ui-system`)
- **Phase 6 — Chromecast, CarPlay & Sideload/Release Pipeline**: Integrate Google Cast SDK + `CastLocalStreamProxy`, CarPlay Audio Scene (`CPTemplateApplicationSceneDelegate`), and GitHub Actions `.ipa` build workflow (Standard Sideload + CarPlay build schemes). (Invoke `/chromecast-local-proxy`, `/carplay-audio-scene`, and `/github-sideload-release`)

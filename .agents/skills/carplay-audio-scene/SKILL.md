---
name: carplay-audio-scene
description: Implements the CarPlay Audio interface (CPTemplateApplicationSceneDelegate, CPTabBarTemplate, CPListTemplate, CPNowPlayingTemplate), Siri/remote command sync, and dual-entitlement Xcode configuration. Use for any CarPlay feature or automotive UI task.
---

# CarPlay Audio Scene

## Workflow
1. **Scene & Entitlement Guard**:
   - Implement `CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate` registered under `CPTemplateApplicationSceneSessionRoleApplication` in `Info.plist`.
   - Keep CarPlay entitlement (`com.apple.developer.carplay-audio`) isolated in `App-CarPlay.entitlements` so standard unsigned sideload builds (`App-Standard.entitlements`) are never blocked on free Apple IDs.
2. **Template Hierarchy (CarPlay HIG Compliant)**:
   - Root `CPTabBarTemplate` with 4 concise tabs (maximum depth `<= 3` levels):
     1. **Home**: Recently Played & Quick Mixes (one-tap play).
     2. **Library**: Albums, Artists, Genres (with thumbnail artwork loaded asynchronously from `ArtworkCache`).
     3. **Playlists**: User Playlists & Smart Playlists.
     4. **Offline**: Downloaded / cached tracks immediately playable in tunnels or weak cellular areas.
   - Use ONLY audio-entitled templates: `CPTabBarTemplate`, `CPListTemplate`, `CPGridTemplate`, `CPNowPlayingTemplate`, `CPAlertTemplate`.
   - **Never** render lyrics, server configuration screens, or prompts telling the driver to pick up the iPhone.
3. **Now Playing & Queue Sync**:
   - Configure `CPNowPlayingTemplate.shared` with Up Next button (`isUpNextButtonEnabled = true`) and Album/Artist button (`isAlbumArtistButtonEnabled = true`).
   - Observe `CPNowPlayingTemplateObserver` to push a `CPListTemplate` for the current `PlaybackQueue` when Up Next is tapped.
   - Keep playback state, artwork, and transport controls synchronized through `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`.
   - Show a loading/buffering state cleanly when waking the Synology DS223 over cellular/VPN, and gracefully fall back to Offline tracks if unreachable.

## Verification
- Verify CarPlay scene compiles cleanly under both `Standard` and `CarPlay` build configurations.
- Test navigation depth (`<= 3` levels), list item cap handling (`CPListTemplate.maximumItemCount`), and Up Next queue synchronization in CarPlay Simulator.

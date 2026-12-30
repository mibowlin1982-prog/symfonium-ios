---
name: ios-architecture-setup
description: Scaffolds the iOS SwiftUI project, Swift Package Manager dependencies (AMSMB2, SFBAudioEngine, GRDB.swift, google-cast-ios-sdk), Info.plist capabilities, dual CarPlay/Standard entitlements, and Keychain security layer. Use at Phase 1 or when adding new modules or entitlements.
---

# iOS Architecture Setup

## Workflow
1. Create or update the modular directory structure defined in `AGENTS.md` (`Core`, `RemoteProviders`, `AudioEngine`, `Casting`, `CarPlay`, `Indexer`, `Features`).
2. Configure Swift Package Manager (`Package.swift` or Xcode project SPM entries) with pinned versions for:
   - `GRDB.swift` (SQLite persistence & FTS5)
   - `AMSMB2` (SMB2/3 client)
   - `SFBAudioEngine` (lossless audio decoding)
   - `https://github.com/googlecast/google-cast-ios-sdk` (v4.8.6+, product `GoogleCastDynamic`)
3. Configure `Info.plist`:
   - `UIBackgroundModes`: `audio`.
   - `NSLocalNetworkUsageDescription`: explain LAN discovery/streaming for Synology DS223 (SMB/WebDAV/FTP) and Chromecast devices.
   - `NSBonjourServices`: `_googlecast._tcp` and `_CC1AD845._googlecast._tcp` (replace `CC1AD845` if using a custom Cast receiver ID).
   - `NSAllowsLocalNetworking = true` (do NOT enable global `NSAllowsArbitraryLoads`).
   - `UIApplicationSceneManifest`: declare both standard phone scene (`UIWindowSceneSessionRoleApplication`) and CarPlay scene (`CPTemplateApplicationSceneSessionRoleApplication` → `CarPlaySceneDelegate`).
4. Create dual entitlements files:
   - `App-Standard.entitlements` (for unsigned/free-account sideloading without CarPlay entitlement).
   - `App-CarPlay.entitlements` (adds `com.apple.developer.carplay-audio = true` for approved Apple Developer provisioning profiles & CarPlay Simulator).
5. Implement `KeychainStore` using `Security.framework` (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and core `Sendable` value models (`ServerProfile` with primary LAN + fallback DDNS/VPN host, `Track`, `Album`, `Artist`, `Playlist`, `SmartPlaylistRule`).

## Verification
- Confirm all models conform to `Sendable`, `Identifiable`, and `Codable`.
- Run `swift build` or `xcodebuild` to verify clean compilation with Swift 6 strict concurrency enabled.

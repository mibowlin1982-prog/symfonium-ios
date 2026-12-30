---
name: github-sideload-release
description: Creates or updates GitHub Actions workflows to build unsigned iOS .ipa packages for personal sideloading (AltStore / SideStore / LiveContainer) or CarPlay-enabled signed builds. Use when setting up CI/CD or release builds.
---

# GitHub Actions iOS Sideload & Release Pipeline

## Workflow
1. Create `.github/workflows/build-ipa.yml` triggered on `workflow_dispatch` (with an optional `include_carplay_entitlement` boolean input, default `false` for free-account sideloading) and version tags (`v*`).
2. Use a `macos-latest` runner with Xcode selected.
3. Select the matching entitlements file:
   - Default sideload build: `App-Standard.entitlements` (omits `com.apple.developer.carplay-audio` so AltStore/SideStore/free Apple ID signing succeeds).
   - CarPlay build (when user has an approved Apple Developer CarPlay profile): `App-CarPlay.entitlements`.
4. Build an unsigned archive (`CODE_SIGNING_ALLOWED=NO`, `CODE_SIGNING_REQUIRED=NO`, `CODE_SIGN_IDENTITY=""`) targeting `generic/platform=iOS`.
5. Package `Payload/<AppName>.app` into `<AppName>-<version>.ipa` and upload as a GitHub Actions artifact (and optional GitHub Release asset).
6. Verify dynamic framework embedding (`AMSMB2` / `libsmb2` AND `GoogleCast.framework`) inside `Payload/<AppName>.app/Frameworks/` so the sideloaded app launches without `dyld: Library not loaded` crashes.

## Verification
- Validate YAML syntax and confirm `Frameworks/` embedding checks (`AMSMB2` + `GoogleCast`) and artifact upload paths match the Xcode target product name.

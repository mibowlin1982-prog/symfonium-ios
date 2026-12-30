---
name: ios-build-verify
description: Runs iOS build checks, Swift unit tests, Swift 6 concurrency audits, and code-quality verification after feature implementation. Use before closing any development phase or fixing compiler/linker errors.
---

# iOS Build & Verification Gate

## Steps
1. Run Swift Package tests for pure Swift modules (`swift test`) if applicable.
2. Run Xcode simulator build check:
   ```bash
   xcodebuild -scheme SymfoniumIOS -destination 'generic/platform=iOS Simulator' -configuration Debug build
   ```
3. Run unit tests on an available iOS Simulator:
   ```bash
   xcodebuild test -scheme SymfoniumIOS -destination 'platform=iOS Simulator,name=iPhone 16 Pro'
   ```
4. Audit for common iOS music-app regressions:
   - Any blocking I/O or database queries on `@MainActor`.
   - Any retain cycles in `AVAudioEngine`, `MPRemoteCommandCenter`, `GCKSessionManager`, or `CPNowPlayingTemplate` observers.
   - Any plaintext secrets or un-scoped `NSAllowsArbitraryLoads`.
5. Summarize build status, test pass/fail counts, and any warnings resolved.

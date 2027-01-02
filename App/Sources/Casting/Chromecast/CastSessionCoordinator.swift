import AudioEngine
import AVFoundation
import Core
import Foundation
@preconcurrency import GoogleCast
import Indexer
import MediaPlayer
import Observation
import UIKit

/// Lightweight representation of a discovered Google Cast receiver for SwiftUI pickers.
public struct CastDeviceSummary: Sendable, Identifiable, Equatable {
    public let id: String
    public let friendlyName: String
    public let modelName: String?
    public let isGroup: Bool

    public init(id: String, friendlyName: String, modelName: String? = nil, isGroup: Bool = false) {
        self.id = id
        self.friendlyName = friendlyName
        self.modelName = modelName
        self.isGroup = isGroup
    }
}

/// Coordinates Google Cast SDK initialization, device discovery, session lifecycle,
/// `CastLocalStreamProxy` start/stop, `AudioPlayerEngine` handoff, and `MPNowPlayingInfoCenter` sync.
@MainActor
@Observable
public final class CastSessionCoordinator {
    public static let defaultReceiverAppID = kGCKDefaultMediaReceiverApplicationID // "CC1AD845"

    public private(set) var isConnected: Bool = false
    public private(set) var isConnecting: Bool = false
    public private(set) var connectedDeviceID: String?
    public private(set) var connectedDeviceName: String?
    public private(set) var connectingDeviceID: String?
    public private(set) var discoveredDevices: [CastDeviceSummary] = []
    public private(set) var playerState: GCKMediaPlayerState = .unknown
    public private(set) var currentStreamPosition: TimeInterval = 0
    public private(set) var currentDuration: TimeInterval = 0
    public private(set) var deviceVolume: Float = 1.0
    public private(set) var isProxyRunning: Bool = false
    public private(set) var lastError: String?

    public let proxy: CastLocalStreamProxy
    private weak var audioEngine: AudioPlayerEngine?
    private let artworkCache: ArtworkCache?
    private let delegateBridge = CastSDKDelegateBridge()
    private let keepAlive = CastBackgroundKeepAlive()

    private var positionSyncTask: Task<Void, Never>?
    private var isObservingSessionManager = false
    private weak var observedRemoteMediaClient: GCKRemoteMediaClient?
    private var activeSessionID: String?
    nonisolated(unsafe) private var lifecycleObservers: [NSObjectProtocol] = []

    private var cachedArtworkHash: String?
    private var cachedArtworkImage: UIImage?
    private var lastNowPlayingSignature: NowPlayingSignature?
    private var lastNowPlayingPushDate: Date?
    private var lastRepeatModeSyncAt: Date = .distantPast
    private var repeatModeRetryCount: Int = 0
    private var lastQueueLoadAt: Date = .distantPast

    private struct NowPlayingSignature: Equatable {
        let trackID: UUID?
        let isPlaying: Bool
        let duration: TimeInterval
    }

    /// Configures `GCKCastContext` once at app launch with `kGCKDefaultMediaReceiverApplicationID` (`CC1AD845`).
    public static func configureCastContext() {
        guard !GCKCastContext.isSharedInstanceInitialized() else { return }
        let criteria = GCKDiscoveryCriteria(applicationID: defaultReceiverAppID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        options.physicalVolumeButtonsWillControlDeviceVolume = true
        // Keep Cast session and control channel alive when the screen locks / app backgrounds.
        options.suspendSessionsWhenBackgrounded = false
        // Custom SwiftUI picker manages discovery explicitly instead of relying on GCKUICastButton taps.
        options.disableDiscoveryAutostart = true
        options.startDiscoveryAfterFirstTapOnCastButton = false
        GCKCastContext.setSharedInstanceWith(options)

        let logFilter = GCKLoggerFilter()
        logFilter.minimumLevel = .warning
        GCKLogger.sharedInstance().filter = logFilter
    }

    public init(
        proxy: CastLocalStreamProxy,
        audioEngine: AudioPlayerEngine? = nil,
        artworkCache: ArtworkCache? = nil
    ) {
        self.proxy = proxy
        self.audioEngine = audioEngine
        self.artworkCache = artworkCache
        self.delegateBridge.owner = self

        Self.configureCastContext()
        attachSessionObservers()
        attachLifecycleObservers()
        if let audioEngine {
            wireCastCallbacks(to: audioEngine)
        }
    }

    deinit {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public func attachAudioEngine(_ engine: AudioPlayerEngine) {
        self.audioEngine = engine
        wireCastCallbacks(to: engine)
    }

    private func wireCastCallbacks(to engine: AudioPlayerEngine) {
        engine.onCastLoadQueue = { [weak self] startPosition in
            await self?.syncCurrentQueueToCast(startPosition: startPosition, reason: "trackSwitch")
        }
        engine.onCastPlayPause = { [weak self] in
            self?.togglePlayPause()
        }
        engine.onCastPause = { [weak self] in
            self?.pause()
        }
        engine.onCastSeek = { [weak self] position in
            self?.seek(to: position)
        }
        engine.onCastNext = { [weak self] in
            self?.skipToNext()
        }
        engine.onCastPrevious = { [weak self] in
            self?.skipToPrevious()
        }
        engine.onCastPlaybackModeChanged = { [weak self] repeatMode, isShuffled in
            self?.syncRepeatModeToCast(repeatMode: repeatMode, isShuffled: isShuffled, reason: "modeChanged")
        }
    }

    // MARK: - Discovery & Connection

    /// Explicitly starts Cast device discovery (required since Cast SDK 4.5+ for custom pickers).
    /// Idempotent so re-opening the picker does not disrupt active mDNS resolution for Cast Groups.
    public func startDiscovery() {
        Self.configureCastContext()
        attachSessionObservers()
        let discovery = GCKCastContext.sharedInstance().discoveryManager
        discovery.passiveScan = false
        if !discovery.discoveryActive {
            discovery.startDiscovery()
            AppLogger.shared.info("Cast", "Discovery started (passiveScan=false)")
        }
        refreshDiscoveredDevices()
    }

    /// Forces a fresh mDNS browse when idle so Google Cast Groups whose leader changed IP or
    /// dynamic port (e.g. 32000-32999) are freshly resolved.
    public func refreshDiscovery() {
        Self.configureCastContext()
        attachSessionObservers()
        let context = GCKCastContext.sharedInstance()
        let discovery = context.discoveryManager
        let sessionConnecting = (context.sessionManager.connectionState == .connecting)

        discovery.passiveScan = false
        if !isConnecting && !isConnected && !sessionConnecting {
            if discovery.discoveryActive {
                discovery.stopDiscovery()
            }
            discovery.startDiscovery()
        } else if !discovery.discoveryActive {
            discovery.startDiscovery()
        }
        refreshDiscoveredDevices()
        AppLogger.shared.info(
            "Cast",
            "Discovery refreshed (devices=\(discoveredDevices.count), connecting=\(isConnecting), connected=\(isConnected), connState=\(context.sessionManager.connectionState.rawValue))"
        )
    }

    /// Stops discovery only when no Cast session is connecting or active. Stopping discovery while
    /// `startSession(with:)` is in flight interrupts mDNS resolution for Google Cast Groups.
    public func stopDiscovery() {
        guard GCKCastContext.isSharedInstanceInitialized() else { return }
        let context = GCKCastContext.sharedInstance()
        let connState = context.sessionManager.connectionState
        guard !isConnecting && !isConnected && connState != .connecting && connState != .connected else {
            AppLogger.shared.info(
                "Cast",
                "Keeping discovery active (connecting=\(isConnecting), connected=\(isConnected), connState=\(connState.rawValue))"
            )
            return
        }
        context.discoveryManager.stopDiscovery()
        AppLogger.shared.info("Cast", "Discovery stopped")
    }

    /// Starts a Cast session with the selected device while keeping discovery active for group resolution.
    /// Returns `true` if `GCKSessionManager.startSession(with:)` accepted the connection request.
    @discardableResult
    public func selectDevice(_ deviceSummary: CastDeviceSummary) -> Bool {
        Self.configureCastContext()
        attachSessionObservers()
        let context = GCKCastContext.sharedInstance()
        let discovery = context.discoveryManager

        // Keep discovery active while establishing a session so speaker group leader updates resolve cleanly.
        discovery.passiveScan = false
        if !discovery.discoveryActive {
            discovery.startDiscovery()
        }

        for index in 0..<discovery.deviceCount {
            let device = discovery.device(at: index)
            if device.deviceID == deviceSummary.id {
                let isGroup = Self.isSpeakerGroup(device)
                let ip = device.networkAddress.ipAddress ?? "nil"
                let connState = context.sessionManager.connectionState
                AppLogger.shared.info(
                    "Cast",
                    "Selecting '\(device.friendlyName ?? "Chromecast")' (id=\(device.deviceID), model=\(device.modelName ?? "nil"), type=\(device.type.rawValue), isGroup=\(isGroup), ip=\(ip), port=\(device.servicePort), discoveryActive=\(discovery.discoveryActive), connState=\(connState.rawValue))"
                )

                isConnecting = true
                connectingDeviceID = device.deviceID
                lastError = nil

                let started = context.sessionManager.startSession(with: device)
                if !started {
                    let currentState = context.sessionManager.connectionState
                    isConnecting = false
                    connectingDeviceID = nil
                    if currentState == .connecting {
                        // Reset stuck GCKSessionManager state (.connecting) so the next tap can reconnect cleanly.
                        AppLogger.shared.warning(
                            "Cast",
                            "startSession returned false for '\(device.friendlyName ?? "Chromecast")' while connState=1 (.connecting) — resetting via endSessionAndStopCasting(false)"
                        )
                        context.sessionManager.endSessionAndStopCasting(false)
                        lastError = "Previous Cast connection was stuck. Connection reset — please tap the device again."
                    } else {
                        lastError = "Unable to start Cast session (state=\(currentState.rawValue))."
                        AppLogger.shared.error(
                            "Cast",
                            "startSession returned false for '\(device.friendlyName ?? "Chromecast")' (connState=\(currentState.rawValue))"
                        )
                    }
                }
                return started
            }
        }

        isConnecting = false
        connectingDeviceID = nil
        lastError = "Selected Cast device is no longer available. Tap refresh to search again."
        AppLogger.shared.warning(
            "Cast",
            "Selected device not found in discovery list (id=\(deviceSummary.id), name='\(deviceSummary.friendlyName)', count=\(discovery.deviceCount))"
        )
        return false
    }

    public func disconnect(stopCasting: Bool = true) {
        keepAlive.stop(reason: "disconnect")
        guard GCKCastContext.isSharedInstanceInitialized() else { return }
        GCKCastContext.sharedInstance().sessionManager.endSessionAndStopCasting(stopCasting)
    }

    // MARK: - Cast Playback Controls

    public func play() {
        observedRemoteMediaClient?.play()
    }

    public func pause() {
        observedRemoteMediaClient?.pause()
    }

    public func togglePlayPause() {
        if playerState == .playing || playerState == .buffering {
            pause()
        } else {
            play()
        }
    }

    public func seek(to position: TimeInterval) {
        let options = GCKMediaSeekOptions()
        options.interval = max(0, position)
        options.resumeState = .play
        observedRemoteMediaClient?.seek(with: options)
        currentStreamPosition = max(0, position)
        syncNowPlayingInfo(force: true)
    }

    public func skipToNext() {
        currentStreamPosition = 0
        observedRemoteMediaClient?.queueNextItem()
    }

    public func skipToPrevious() {
        currentStreamPosition = 0
        observedRemoteMediaClient?.queuePreviousItem()
    }

    public func setVolume(_ volume: Float) {
        let clamped = min(1.0, max(0.0, volume))
        deviceVolume = clamped
        GCKCastContext.sharedInstance().sessionManager.currentCastSession?.setDeviceVolume(clamped)
    }

    /// Loads the current `AudioPlayerEngine` queue onto the active Cast session.
    /// - Parameters:
    ///   - startPosition: Explicit play position (e.g. `0` when user taps a new song);
    ///     defaults to `audioEngine.elapsedTime` when handing off an active local session.
    ///   - reason: Short diagnostic tag identifying what triggered the queue load.
    public func syncCurrentQueueToCast(
        startPosition: TimeInterval? = nil,
        reason: String = "manual"
    ) async {
        guard let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession,
              let remoteClient = session.remoteMediaClient,
              let audioEngine else {
            return
        }

        let resolvedStartPosition = max(0, startPosition ?? audioEngine.elapsedTime)
        let (items, startIndex) = await CastQueueSync.buildQueueItems(
            from: audioEngine.queue,
            proxy: proxy,
            startPosition: resolvedStartPosition
        )

        guard !items.isEmpty else { return }

        let options = GCKMediaQueueLoadOptions()
        options.startIndex = startIndex
        options.playPosition = resolvedStartPosition
        let castRepeat = CastQueueSync.castRepeatMode(
            repeatMode: audioEngine.queue.repeatMode,
            isShuffled: audioEngine.queue.isShuffled
        )
        options.repeatMode = castRepeat

        lastRepeatModeSyncAt = Date()
        lastQueueLoadAt = Date()
        repeatModeRetryCount = 0

        AppLogger.shared.info(
            "Cast",
            "Loading \(items.count) items onto Cast '\(connectedDeviceName ?? "Chromecast")' (startIndex=\(startIndex), startPos=\(String(format: "%.1f", resolvedStartPosition))s, repeatMode=\(Self.repeatModeLabel(castRepeat)), reason=\(reason))"
        )
        remoteClient.queueLoad(items, with: options)
    }

    /// Pushes live Repeat/Shuffle changes to the active Google Cast queue via `queueSetRepeatMode`.
    public func syncRepeatModeToCast(
        repeatMode: RepeatMode,
        isShuffled: Bool,
        reason: String = "modeChanged"
    ) {
        guard isConnected,
              let remoteClient = GCKCastContext.sharedInstance().sessionManager.currentCastSession?.remoteMediaClient else {
            return
        }
        let castRepeat = CastQueueSync.castRepeatMode(repeatMode: repeatMode, isShuffled: isShuffled)
        lastRepeatModeSyncAt = Date()
        if reason != "receiverMismatchRetry" {
            repeatModeRetryCount = 0
        }
        _ = remoteClient.queueSetRepeatMode(castRepeat)
        AppLogger.shared.info(
            "Cast",
            "Synced repeat mode to Cast '\(connectedDeviceName ?? "Chromecast")' (repeat=\(repeatMode.rawValue), shuffle=\(isShuffled), castMode=\(Self.repeatModeLabel(castRepeat)), reason=\(reason))"
        )
    }

    private nonisolated static func repeatModeLabel(_ mode: GCKMediaRepeatMode) -> String {
        switch mode {
        case .off: return "off"
        case .single: return "single"
        case .all: return "all"
        case .allAndShuffle: return "allAndShuffle"
        case .unchanged: return "unchanged"
        @unknown default: return "unknown(\(mode.rawValue))"
        }
    }

    // MARK: - SDK Observer Wiring

    private func attachLifecycleObservers() {
        let center = NotificationCenter.default
        let backgroundObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let connState = GCKCastContext.isSharedInstanceInitialized()
                    ? GCKCastContext.sharedInstance().sessionManager.connectionState.rawValue
                    : -1
                AppLogger.shared.info(
                    "Cast",
                    "App entered background (connected=\(self.isConnected), proxy=\(self.isProxyRunning), keepAlive=\(self.keepAlive.isRunning), playerState=\(self.playerState.rawValue), connState=\(connState))"
                )
            }
        }
        let foregroundObserver = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let connState = GCKCastContext.isSharedInstanceInitialized()
                    ? GCKCastContext.sharedInstance().sessionManager.connectionState.rawValue
                    : -1
                AppLogger.shared.info(
                    "Cast",
                    "App entering foreground (connected=\(self.isConnected), proxy=\(self.isProxyRunning), keepAlive=\(self.keepAlive.isRunning), playerState=\(self.playerState.rawValue), connState=\(connState))"
                )
            }
        }
        lifecycleObservers = [backgroundObserver, foregroundObserver]
    }

    private func attachSessionObservers() {
        guard !isObservingSessionManager else { return }
        let context = GCKCastContext.sharedInstance()
        context.sessionManager.add(delegateBridge)
        context.discoveryManager.add(delegateBridge)
        GCKLogger.sharedInstance().delegate = delegateBridge
        isObservingSessionManager = true
        refreshDiscoveredDevices()
    }

    fileprivate func refreshDiscoveredDevices() {
        guard GCKCastContext.isSharedInstanceInitialized() else { return }
        let discovery = GCKCastContext.sharedInstance().discoveryManager
        var list: [CastDeviceSummary] = []
        for index in 0..<discovery.deviceCount {
            let device = discovery.device(at: index)
            list.append(
                CastDeviceSummary(
                    id: device.deviceID,
                    friendlyName: device.friendlyName ?? "Chromecast",
                    modelName: device.modelName,
                    isGroup: Self.isSpeakerGroup(device)
                )
            )
        }
        discoveredDevices = list
    }

    fileprivate func handleSessionWillStart(_ session: GCKCastSession) {
        let device = session.device
        let ip = device.networkAddress.ipAddress ?? "nil"
        isConnecting = true
        connectingDeviceID = device.deviceID
        AppLogger.shared.info(
            "Cast",
            "Session starting '\(device.friendlyName ?? "Chromecast")' (id=\(session.sessionID ?? "nil"), deviceID=\(device.deviceID), isGroup=\(Self.isSpeakerGroup(device)), ip=\(ip), port=\(device.servicePort))"
        )
    }

    fileprivate func handleSessionStarted(_ session: GCKCastSession) {
        let sessionID = session.sessionID
        let existingState = session.remoteMediaClient?.mediaStatus?.playerState ?? .unknown
        let savedLocalPosition = audioEngine?.elapsedTime ?? 0
        let isSameActiveSession = (isConnected && sessionID != nil && sessionID == activeSessionID)

        AppLogger.shared.info(
            "Cast",
            "Session started '\(session.device.friendlyName ?? "Chromecast")' (id=\(sessionID ?? "nil"), deviceID=\(session.device.deviceID), same=\(isSameActiveSession), existingState=\(existingState.rawValue), localPos=\(String(format: "%.1f", savedLocalPosition))s)"
        )

        activeSessionID = sessionID
        isConnecting = false
        connectingDeviceID = nil
        isConnected = true
        connectedDeviceID = session.device.deviceID
        lastError = nil
        connectedDeviceName = session.device.friendlyName
        deviceVolume = session.currentDeviceVolume

        attachRemoteMediaClientObserver(session.remoteMediaClient)
        audioEngine?.handleCastDidConnect()
        keepAlive.start(reason: "sessionStarted")

        let receiverAlreadyActive = (existingState == .playing || existingState == .buffering || existingState == .paused)

        Task {
            do {
                _ = try await proxy.start()
                isProxyRunning = true
                if !isSameActiveSession && !receiverAlreadyActive {
                    await syncCurrentQueueToCast(startPosition: savedLocalPosition, reason: "sessionStart")
                }
                startPositionSyncTimer()
                syncNowPlayingInfo(force: true)
            } catch {
                isProxyRunning = false
                lastError = error.localizedDescription
                AppLogger.shared.error("Cast", "Proxy start failed: \(error.localizedDescription)")
            }
        }
    }

    fileprivate func handleSessionResumed(_ session: GCKCastSession) {
        let sessionID = session.sessionID
        let existingState = session.remoteMediaClient?.mediaStatus?.playerState ?? .unknown
        AppLogger.shared.info(
            "Cast",
            "Session resumed '\(session.device.friendlyName ?? "Chromecast")' (id=\(sessionID ?? "nil"), deviceID=\(session.device.deviceID), state=\(existingState.rawValue)) — preserving current playback"
        )

        activeSessionID = sessionID
        isConnecting = false
        connectingDeviceID = nil
        isConnected = true
        connectedDeviceID = session.device.deviceID
        lastError = nil
        connectedDeviceName = session.device.friendlyName
        deviceVolume = session.currentDeviceVolume

        attachRemoteMediaClientObserver(session.remoteMediaClient)
        audioEngine?.handleCastDidConnect()
        keepAlive.start(reason: "sessionResumed")

        Task {
            do {
                // Always verify/rebind proxy listener on resume in case iOS tore it down during sleep.
                _ = try await proxy.start()
                isProxyRunning = true
                if let status = session.remoteMediaClient?.mediaStatus {
                    handleMediaStatusUpdated(status)
                }
                startPositionSyncTimer()
                syncNowPlayingInfo(force: true)
            } catch {
                isProxyRunning = false
                lastError = error.localizedDescription
                AppLogger.shared.error("Cast", "Proxy start failed on resume: \(error.localizedDescription)")
            }
        }
    }

    fileprivate func handleSessionSuspended(reason: GCKConnectionSuspendReason) {
        AppLogger.shared.warning("Cast", "Session suspended (reason=\(reason.rawValue))")
    }

    /// Handles `didFailToStart` separately from `didEnd` so a failed Cast connection attempt
    /// (e.g. speaker group timeout) does NOT interrupt or restart local playback from `0s`.
    fileprivate func handleSessionFailedToStart(error: Error) {
        let wasCastActive = isConnected || (audioEngine?.isCastActive == true)
        let shouldStopProxy = isProxyRunning
        let resumePosition = wasCastActive && currentStreamPosition > 0 ? currentStreamPosition : nil

        AppLogger.shared.error(
            "Cast",
            "Session failed to start (wasCastActive=\(wasCastActive), err=\(Self.describeError(error)))"
        )

        positionSyncTask?.cancel()
        positionSyncTask = nil
        observedRemoteMediaClient?.remove(delegateBridge)
        observedRemoteMediaClient = nil
        activeSessionID = nil
        lastNowPlayingSignature = nil
        lastNowPlayingPushDate = nil
        keepAlive.stop(reason: "sessionFailedToStart")

        isConnecting = false
        connectingDeviceID = nil
        isConnected = false
        connectedDeviceID = nil
        isProxyRunning = false
        connectedDeviceName = nil
        if wasCastActive {
            playerState = .idle
        }
        lastError = error.localizedDescription

        if shouldStopProxy || wasCastActive {
            Task {
                if shouldStopProxy {
                    await proxy.stop()
                }
                if wasCastActive {
                    await audioEngine?.handleCastDidDisconnect(resumeAt: resumePosition)
                }
            }
        }
    }

    fileprivate func handleSessionEnded(error: Error?) {
        let wasCastActive = isConnected || (audioEngine?.isCastActive == true)
        let shouldStopProxy = isProxyRunning
        let resumePosition = wasCastActive && currentStreamPosition > 0 ? currentStreamPosition : nil
        let resumeLabel = resumePosition.map { String(format: "%.1fs", $0) } ?? "nil"
        AppLogger.shared.info(
            "Cast",
            "Session ended (wasCastActive=\(wasCastActive), resumePos=\(resumeLabel), err=\(Self.describeError(error)))"
        )

        positionSyncTask?.cancel()
        positionSyncTask = nil
        observedRemoteMediaClient?.remove(delegateBridge)
        observedRemoteMediaClient = nil
        activeSessionID = nil
        lastNowPlayingSignature = nil
        lastNowPlayingPushDate = nil
        keepAlive.stop(reason: "sessionEnded")

        isConnecting = false
        connectingDeviceID = nil
        isConnected = false
        connectedDeviceID = nil
        isProxyRunning = false
        connectedDeviceName = nil
        playerState = .idle
        repeatModeRetryCount = 0
        if let error {
            lastError = error.localizedDescription
        }

        if shouldStopProxy || wasCastActive {
            Task {
                if shouldStopProxy {
                    await proxy.stop()
                }
                if wasCastActive {
                    await audioEngine?.handleCastDidDisconnect(resumeAt: resumePosition)
                }
            }
        }
    }

    private nonisolated static func isSpeakerGroup(_ device: GCKDevice) -> Bool {
        device.type == .speakerGroup
            || (device.modelName?.localizedCaseInsensitiveContains("Group") == true)
    }

    private nonisolated static func describeError(_ error: Error?) -> String {
        guard let error else { return "none" }
        let nsError = error as NSError
        return "\(error.localizedDescription) [domain=\(nsError.domain) code=\(nsError.code)]"
    }

    fileprivate func handleDeviceVolumeUpdated(_ volume: Float) {
        deviceVolume = volume
    }

    fileprivate func handleMediaStatusUpdated(_ mediaStatus: GCKMediaStatus?) {
        guard let mediaStatus else { return }
        playerState = mediaStatus.playerState
        currentStreamPosition = mediaStatus.streamPosition
        if let duration = mediaStatus.mediaInformation?.streamDuration, duration > 0 {
            currentDuration = duration
        }

        let isPlaying = (mediaStatus.playerState == .playing || mediaStatus.playerState == .buffering)
        var syncedTrack: Track?
        if let audioEngine,
           let customData = mediaStatus.mediaInformation?.customData as? [String: Any],
           let idStr = customData["queueItemID"] as? String,
           let itemID = UUID(uuidString: idStr),
           let idx = audioEngine.queue.items.firstIndex(where: { $0.id == itemID }) {
            if audioEngine.queue.currentIndex != idx {
                audioEngine.queue.jump(to: idx)
            }
            syncedTrack = audioEngine.queue.items[idx].track
        }
        audioEngine?.applyRemoteCastState(
            track: syncedTrack,
            elapsedTime: currentStreamPosition,
            duration: currentDuration,
            isPlaying: isPlaying
        )
        reconcileReceiverRepeatModeIfNeeded(mediaStatus)
        syncNowPlayingInfo(force: true)
    }

    /// Guards against Google Cast Default Media Receiver dropping `repeatMode` during `QUEUE_LOAD`
    /// or queue transitions by re-issuing `queueSetRepeatMode` when `mediaStatus.queueRepeatMode` disagrees.
    private func reconcileReceiverRepeatModeIfNeeded(_ mediaStatus: GCKMediaStatus) {
        guard isConnected,
              let audioEngine,
              mediaStatus.playerState == .playing
                || mediaStatus.playerState == .paused
                || mediaStatus.playerState == .buffering else {
            return
        }
        let desired = CastQueueSync.castRepeatMode(
            repeatMode: audioEngine.queue.repeatMode,
            isShuffled: audioEngine.queue.isShuffled
        )
        let actual = mediaStatus.queueRepeatMode
        if actual == desired {
            repeatModeRetryCount = 0
            return
        }
        let now = Date()
        guard repeatModeRetryCount < 2,
              now.timeIntervalSince(lastQueueLoadAt) >= 1.5,
              now.timeIntervalSince(lastRepeatModeSyncAt) >= 3.0 else {
            return
        }
        repeatModeRetryCount += 1
        AppLogger.shared.warning(
            "Cast",
            "Receiver repeatMode mismatch (actual=\(Self.repeatModeLabel(actual)), desired=\(Self.repeatModeLabel(desired)), attempt=\(repeatModeRetryCount)) — re-syncing"
        )
        syncRepeatModeToCast(
            repeatMode: audioEngine.queue.repeatMode,
            isShuffled: audioEngine.queue.isShuffled,
            reason: "receiverMismatchRetry"
        )
    }

    private func attachRemoteMediaClientObserver(_ client: GCKRemoteMediaClient?) {
        if observedRemoteMediaClient === client { return }
        observedRemoteMediaClient?.remove(delegateBridge)
        observedRemoteMediaClient = client
        client?.add(delegateBridge)
    }

    private func startPositionSyncTimer() {
        positionSyncTask?.cancel()
        positionSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isConnected, let client = self.observedRemoteMediaClient else {
                    return
                }
                self.currentStreamPosition = client.approximateStreamPosition()
                let isPlaying = (self.playerState == .playing || self.playerState == .buffering)
                self.audioEngine?.applyRemoteCastState(
                    track: nil,
                    elapsedTime: self.currentStreamPosition,
                    duration: self.currentDuration,
                    isPlaying: isPlaying
                )
                self.syncNowPlayingInfo(force: false)
            }
        }
    }

    private func syncNowPlayingInfo(force: Bool = false) {
        guard isConnected, let audioEngine else { return }
        let track = audioEngine.currentTrack ?? audioEngine.queue.currentTrack
        let isPlaying = (playerState == .playing || playerState == .buffering)
        let rate: Double = isPlaying ? 1.0 : 0.0
        let duration = currentDuration > 0 ? currentDuration : (track?.duration ?? 0)
        let signature = NowPlayingSignature(trackID: track?.id, isPlaying: isPlaying, duration: duration)
        let now = Date()

        if !force,
           signature == lastNowPlayingSignature,
           let lastPush = lastNowPlayingPushDate,
           now.timeIntervalSince(lastPush) < 5.0 {
            return
        }

        lastNowPlayingSignature = signature
        lastNowPlayingPushDate = now
        let position = currentStreamPosition
        let targetTrackID = track?.id

        let artworkHash: String? = track.map { t in
            t.artworkHash
                ?? ArtworkCache.albumHash(
                    albumTitle: t.albumTitle,
                    albumArtist: t.albumArtistName ?? t.artistName
                )
        }

        if let artworkHash, artworkHash == cachedArtworkHash {
            audioEngine.nowPlayingBridge.updateNowPlaying(
                track: track,
                elapsedTime: position,
                duration: duration,
                playbackRate: rate,
                artworkImage: cachedArtworkImage
            )
            return
        }

        Task { [weak self] in
            var loadedImage: UIImage?
            if let artworkHash, let artworkCache = self?.artworkCache {
                var cachedURL = await artworkCache.cachedArtworkURL(albumHash: artworkHash, size: .nowPlaying1000)
                if cachedURL == nil {
                    cachedURL = await artworkCache.cachedArtworkURL(albumHash: artworkHash, size: .grid300)
                }
                if let url = cachedURL,
                   let data = try? Data(contentsOf: url) {
                    loadedImage = UIImage(data: data)
                }
            }
            guard let self, self.isConnected, let engine = self.audioEngine else { return }
            let currentID = (engine.currentTrack ?? engine.queue.currentTrack)?.id
            guard currentID == targetTrackID else { return }
            self.cachedArtworkHash = artworkHash
            self.cachedArtworkImage = loadedImage
            let livePlaying = (self.playerState == .playing || self.playerState == .buffering)
            engine.nowPlayingBridge.updateNowPlaying(
                track: track,
                elapsedTime: self.currentStreamPosition,
                duration: self.currentDuration > 0 ? self.currentDuration : (track?.duration ?? 0),
                playbackRate: livePlaying ? 1.0 : 0.0,
                artworkImage: loadedImage
            )
        }
    }
}

// MARK: - Background Keep-Alive (Prevents iOS Lock-Screen Suspension of CastLocalStreamProxy)

/// Plays a looped in-memory 1-second 8kHz 16-bit mono digital-silence WAV at `volume = 0.0`
/// while a Chromecast session is active so iOS keeps the process, `CastLocalStreamProxy`,
/// and Cast control channel alive when the screen is locked.
@MainActor
private final class CastBackgroundKeepAlive {
    private static let silentWAVData: Data = makeSilentWAVData(sampleRate: 8_000, durationSeconds: 1)

    private var player: AVAudioPlayer?
    private(set) var isRunning: Bool = false

    func start(reason: String) {
        if isRunning, player?.isPlaying == true {
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playback,
                mode: .default,
                policy: .longFormAudio,
                options: []
            )
            try session.setActive(true)

            let audioPlayer = try AVAudioPlayer(data: Self.silentWAVData, fileTypeHint: AVFileType.wav.rawValue)
            audioPlayer.numberOfLoops = -1
            audioPlayer.volume = 0.0
            audioPlayer.prepareToPlay()
            let started = audioPlayer.play()
            player = audioPlayer
            isRunning = started
            AppLogger.shared.info("CastKeepAlive", "Started silent background keep-alive (ok=\(started), reason=\(reason))")
        } catch {
            isRunning = false
            AppLogger.shared.error("CastKeepAlive", "Failed to start keep-alive (reason=\(reason)): \(error.localizedDescription)")
        }
    }

    func stop(reason: String) {
        guard player != nil || isRunning else { return }
        player?.stop()
        player = nil
        isRunning = false
        AppLogger.shared.info("CastKeepAlive", "Stopped silent background keep-alive (reason=\(reason))")
    }

    private static func makeSilentWAVData(sampleRate: UInt32, durationSeconds: UInt32) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataSize = sampleRate * durationSeconds * UInt32(blockAlign)
        let riffChunkSize = 36 + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffChunkSize, to: &data)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &data)
        appendLE(UInt16(1), to: &data)
        appendLE(channels, to: &data)
        appendLE(sampleRate, to: &data)
        appendLE(byteRate, to: &data)
        appendLE(blockAlign, to: &data)
        appendLE(bitsPerSample, to: &data)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize, to: &data)
        data.append(Data(count: Int(dataSize)))
        return data
    }

    private static func appendLE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

// MARK: - Weak NSObject Bridge (Prevents Retain Cycles)

private final class CastSDKDelegateBridge: NSObject, GCKSessionManagerListener, GCKRemoteMediaClientListener, GCKDiscoveryManagerListener, GCKLoggerDelegate, @unchecked Sendable {
    weak var owner: CastSessionCoordinator?

    func logMessage(_ message: String, at level: GCKLoggerLevel, fromFunction function: String, location: String) {
        let formatted = "[lvl=\(level.rawValue)] \(function): \(message)"
        if level == .error {
            AppLogger.shared.error("CastSDK", formatted)
        } else {
            AppLogger.shared.warning("CastSDK", formatted)
        }
    }

    func didUpdateDeviceList() {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.refreshDiscoveredDevices()
        }
    }

    func didUpdate(_ device: GCKDevice, at index: UInt) {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.refreshDiscoveredDevices()
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, willStart session: GCKSession) {
        guard let castSession = session as? GCKCastSession else { return }
        nonisolated(unsafe) let sessionRef = castSession
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionWillStart(sessionRef)
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKSession) {
        guard let castSession = session as? GCKCastSession else { return }
        nonisolated(unsafe) let sessionRef = castSession
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionStarted(sessionRef)
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didResumeSession session: GCKSession) {
        guard let castSession = session as? GCKCastSession else { return }
        nonisolated(unsafe) let sessionRef = castSession
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionResumed(sessionRef)
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didSuspend session: GCKSession, with reason: GCKConnectionSuspendReason) {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionSuspended(reason: reason)
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKSession, withError error: Error?) {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionEnded(error: error)
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didFailToStart session: GCKSession, withError error: Error) {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionFailedToStart(error: error)
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didUpdate device: GCKDevice, volume: Float) {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleDeviceVolumeUpdated(volume)
        }
    }

    func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) {
        nonisolated(unsafe) let statusRef = mediaStatus
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleMediaStatusUpdated(statusRef)
        }
    }
}

import AudioEngine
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

    private var positionSyncTask: Task<Void, Never>?
    private var isObservingSessionManager = false
    private weak var observedRemoteMediaClient: GCKRemoteMediaClient?
    private var activeSessionID: String?

    /// Configures `GCKCastContext` once at app launch with `kGCKDefaultMediaReceiverApplicationID` (`CC1AD845`).
    public static func configureCastContext() {
        guard !GCKCastContext.isSharedInstanceInitialized() else { return }
        let criteria = GCKDiscoveryCriteria(applicationID: defaultReceiverAppID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        options.physicalVolumeButtonsWillControlDeviceVolume = true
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
        if let audioEngine {
            wireCastCallbacks(to: audioEngine)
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
                    lastError = "Unable to start Cast session (state=\(currentState.rawValue))."
                    AppLogger.shared.error(
                        "Cast",
                        "startSession returned false for '\(device.friendlyName ?? "Chromecast")' (connState=\(currentState.rawValue))"
                    )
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
        syncNowPlayingInfo()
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
        options.repeatMode = CastQueueSync.castRepeatMode(
            repeatMode: audioEngine.queue.repeatMode,
            isShuffled: audioEngine.queue.isShuffled
        )

        AppLogger.shared.info(
            "Cast",
            "Loading \(items.count) items onto Cast '\(connectedDeviceName ?? "Chromecast")' (startIndex=\(startIndex), startPos=\(String(format: "%.1f", resolvedStartPosition))s, reason=\(reason))"
        )
        remoteClient.queueLoad(items, with: options)
    }

    // MARK: - SDK Observer Wiring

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

        let receiverAlreadyActive = (existingState == .playing || existingState == .buffering || existingState == .paused)

        Task {
            do {
                if !isProxyRunning {
                    _ = try await proxy.start()
                    isProxyRunning = true
                }
                if !isSameActiveSession && !receiverAlreadyActive {
                    await syncCurrentQueueToCast(startPosition: savedLocalPosition, reason: "sessionStart")
                }
                startPositionSyncTimer()
                syncNowPlayingInfo()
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

        Task {
            do {
                if !isProxyRunning {
                    _ = try await proxy.start()
                    isProxyRunning = true
                }
                if let status = session.remoteMediaClient?.mediaStatus {
                    handleMediaStatusUpdated(status)
                }
                startPositionSyncTimer()
                syncNowPlayingInfo()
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

        isConnecting = false
        connectingDeviceID = nil
        isConnected = false
        connectedDeviceID = nil
        isProxyRunning = false
        connectedDeviceName = nil
        playerState = .idle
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
        syncNowPlayingInfo()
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
                self.syncNowPlayingInfo()
            }
        }
    }

    private func syncNowPlayingInfo() {
        guard isConnected, let audioEngine else { return }
        let track = audioEngine.currentTrack ?? audioEngine.queue.currentTrack
        let rate: Double = (playerState == .playing || playerState == .buffering) ? 1.0 : 0.0
        let duration = currentDuration > 0 ? currentDuration : (track?.duration ?? 0)

        Task {
            var artworkImage: UIImage?
            if let track, let artworkCache {
                let hash = track.artworkHash
                    ?? ArtworkCache.albumHash(
                        albumTitle: track.albumTitle,
                        albumArtist: track.albumArtistName ?? track.artistName
                    )
                var cachedURL = await artworkCache.cachedArtworkURL(albumHash: hash, size: .nowPlaying1000)
                if cachedURL == nil {
                    cachedURL = await artworkCache.cachedArtworkURL(albumHash: hash, size: .grid300)
                }
                if let url = cachedURL,
                   let data = try? Data(contentsOf: url) {
                    artworkImage = UIImage(data: data)
                }
            }
            audioEngine.nowPlayingBridge.updateNowPlaying(
                track: track,
                elapsedTime: currentStreamPosition,
                duration: duration,
                playbackRate: rate,
                artworkImage: artworkImage
            )
        }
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

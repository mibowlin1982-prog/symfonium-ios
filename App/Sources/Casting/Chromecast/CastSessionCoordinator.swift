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

    public init(id: String, friendlyName: String, modelName: String? = nil) {
        self.id = id
        self.friendlyName = friendlyName
        self.modelName = modelName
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
    public private(set) var connectedDeviceName: String?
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
        GCKCastContext.setSharedInstanceWith(options)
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
    public func startDiscovery() {
        Self.configureCastContext()
        let discovery = GCKCastContext.sharedInstance().discoveryManager
        discovery.passiveScan = false
        discovery.startDiscovery()
        refreshDiscoveredDevices()
    }

    public func stopDiscovery() {
        guard GCKCastContext.isSharedInstanceInitialized() else { return }
        GCKCastContext.sharedInstance().discoveryManager.stopDiscovery()
    }

    public func selectDevice(_ deviceSummary: CastDeviceSummary) {
        Self.configureCastContext()
        let context = GCKCastContext.sharedInstance()
        let discovery = context.discoveryManager
        for index in 0..<discovery.deviceCount {
            let device = discovery.device(at: index)
            if device.deviceID == deviceSummary.id {
                isConnecting = true
                lastError = nil
                context.sessionManager.startSession(with: device)
                return
            }
        }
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
                    modelName: device.modelName
                )
            )
        }
        discoveredDevices = list
    }

    fileprivate func handleSessionStarted(_ session: GCKCastSession) {
        let sessionID = session.sessionID
        let existingState = session.remoteMediaClient?.mediaStatus?.playerState ?? .unknown
        let savedLocalPosition = audioEngine?.elapsedTime ?? 0
        let isSameActiveSession = (isConnected && sessionID != nil && sessionID == activeSessionID)

        AppLogger.shared.info(
            "Cast",
            "Session started '\(session.device.friendlyName ?? "Chromecast")' (id=\(sessionID ?? "nil"), same=\(isSameActiveSession), existingState=\(existingState.rawValue), localPos=\(String(format: "%.1f", savedLocalPosition))s)"
        )

        activeSessionID = sessionID
        isConnecting = false
        isConnected = true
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
            }
        }
    }

    fileprivate func handleSessionResumed(_ session: GCKCastSession) {
        let sessionID = session.sessionID
        let existingState = session.remoteMediaClient?.mediaStatus?.playerState ?? .unknown
        AppLogger.shared.info(
            "Cast",
            "Session resumed '\(session.device.friendlyName ?? "Chromecast")' (id=\(sessionID ?? "nil"), state=\(existingState.rawValue)) — preserving current playback"
        )

        activeSessionID = sessionID
        isConnecting = false
        isConnected = true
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
            }
        }
    }

    fileprivate func handleSessionEnded(error: Error?) {
        let resumePosition = currentStreamPosition > 0 ? currentStreamPosition : nil
        AppLogger.shared.info(
            "Cast",
            "Session ended (resumePos=\(resumePosition.map { String(format: "%.1f", $0) } ?? "nil")s, err=\(error?.localizedDescription ?? "none"))"
        )

        positionSyncTask?.cancel()
        positionSyncTask = nil
        observedRemoteMediaClient?.remove(delegateBridge)
        observedRemoteMediaClient = nil
        activeSessionID = nil

        isConnecting = false
        isConnected = false
        isProxyRunning = false
        connectedDeviceName = nil
        playerState = .idle
        if let error {
            lastError = error.localizedDescription
        }

        Task {
            await proxy.stop()
            await audioEngine?.handleCastDidDisconnect(resumeAt: resumePosition)
        }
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

private final class CastSDKDelegateBridge: NSObject, GCKSessionManagerListener, GCKRemoteMediaClientListener, GCKDiscoveryManagerListener, @unchecked Sendable {
    weak var owner: CastSessionCoordinator?

    func didUpdateDeviceList() {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.refreshDiscoveredDevices()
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

    func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKSession, withError error: Error?) {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionEnded(error: error)
        }
    }

    func sessionManager(_ sessionManager: GCKSessionManager, didFailToStart session: GCKSession, withError error: Error) {
        let owner = self.owner
        Task { @MainActor [weak owner] in
            owner?.handleSessionEnded(error: error)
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

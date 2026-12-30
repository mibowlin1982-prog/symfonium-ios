import Core
import Foundation
import RemoteProviders

/// Holds a pre-opened, pre-buffered `BufferedRemoteInputSource` for a queued next track.
public struct PreparedTrackSource: Sendable {
    public let queueItemID: UUID
    public let track: Track
    public let inputSource: BufferedRemoteInputSource

    public init(queueItemID: UUID, track: Track, inputSource: BufferedRemoteInputSource) {
        self.queueItemID = queueItemID
        self.track = track
        self.inputSource = inputSource
    }
}

/// Coordinates pre-opening and pre-buffering of the next track when `<= 15s` remain
/// on the currently playing track, enabling zero-gap transitions.
@MainActor
public final class GaplessScheduler {
    private var preparedNext: PreparedTrackSource?
    private var preparationTask: Task<Void, Never>?
    private var preparingItemID: UUID?

    public init() {}

    public var currentPreparedItemID: UUID? {
        preparedNext?.queueItemID ?? preparingItemID
    }

    public var hasPreparedNext: Bool {
        preparedNext != nil
    }

    /// Evaluates whether the next track in `queue` should be pre-opened and pre-buffered
    /// (`remaining <= queue.gaplessPreselectThreshold`, default 15s).
    public func evaluatePrebuffer(
        elapsed: TimeInterval,
        duration: TimeInterval,
        queue: PlaybackQueue,
        providerResolver: @escaping @Sendable (UUID) async -> (any RemoteMediaProvider)?,
        offlineCacheManager: OfflineCacheManager?
    ) {
        guard let nextItem = queue.evaluateGaplessPreselection(elapsed: elapsed, duration: duration) else {
            // User scrubbed backward above threshold or no next track exists.
            invalidatePrepared()
            return
        }

        // Already prepared or currently preparing this exact queue item.
        if preparedNext?.queueItemID == nextItem.id || preparingItemID == nextItem.id {
            return
        }

        // Queue order changed; discard stale preparation and start for new next item.
        invalidatePrepared()
        preparingItemID = nextItem.id

        let track = nextItem.track
        let itemID = nextItem.id

        preparationTask = Task { [weak self] in
            guard let provider = await providerResolver(track.serverID) else {
                await MainActor.run {
                    if self?.preparingItemID == itemID {
                        self?.preparingItemID = nil
                    }
                }
                return
            }

            let inputSource = BufferedRemoteInputSource(
                track: track,
                provider: provider,
                offlineCacheManager: offlineCacheManager
            )

            do {
                try await inputSource.open()
                guard !Task.isCancelled else {
                    inputSource.close()
                    return
                }
                await MainActor.run {
                    guard let self, self.preparingItemID == itemID else {
                        inputSource.close()
                        return
                    }
                    self.preparedNext = PreparedTrackSource(
                        queueItemID: itemID,
                        track: track,
                        inputSource: inputSource
                    )
                    self.preparingItemID = nil
                }
            } catch {
                inputSource.close()
                await MainActor.run {
                    if self?.preparingItemID == itemID {
                        self?.preparingItemID = nil
                    }
                }
            }
        }
    }

    /// Consumes and returns the pre-buffered `BufferedRemoteInputSource` if it matches `queueItemID`.
    public func consumePreparedSource(for queueItemID: UUID) -> BufferedRemoteInputSource? {
        guard let prepared = preparedNext, prepared.queueItemID == queueItemID else {
            return nil
        }
        preparedNext = nil
        preparingItemID = nil
        preparationTask?.cancel()
        preparationTask = nil
        return prepared.inputSource
    }

    /// Cancels any in-flight preparation and closes any unused pre-opened input source.
    public func invalidatePrepared() {
        preparationTask?.cancel()
        preparationTask = nil
        preparingItemID = nil
        preparedNext?.inputSource.close()
        preparedNext = nil
    }
}

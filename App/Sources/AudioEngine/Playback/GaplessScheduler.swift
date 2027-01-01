import Core
import Foundation
import RemoteProviders

/// Holds a pre-opened, pre-buffered `BufferedRemoteInputSource` (and optionally a pre-opened
/// `PCMTrackDecoder`) for a queued next track.
public struct PreparedTrackSource: Sendable {
    public let queueItemID: UUID
    public let track: Track
    public let inputSource: BufferedRemoteInputSource
    let decoder: (any PCMTrackDecoder)?

    public init(queueItemID: UUID, track: Track, inputSource: BufferedRemoteInputSource) {
        self.queueItemID = queueItemID
        self.track = track
        self.inputSource = inputSource
        self.decoder = nil
    }

    init(
        queueItemID: UUID,
        track: Track,
        inputSource: BufferedRemoteInputSource,
        decoder: (any PCMTrackDecoder)?
    ) {
        self.queueItemID = queueItemID
        self.track = track
        self.inputSource = inputSource
        self.decoder = decoder
    }
}

/// Thread-safe handoff slot read synchronously by `AudioPlayerEngine`'s decode loop at exact track EOF
/// so the next track's PCM buffers are scheduled back-to-back onto the same running `AVAudioPlayerNode`
/// with zero gap and zero main-actor hop.
final class PreparedNextDecoderBox: @unchecked Sendable {
    struct Entry: Sendable {
        let sourceItemID: UUID
        let queueItemID: UUID
        let track: Track
        let inputSource: BufferedRemoteInputSource
        let decoder: any PCMTrackDecoder
    }

    private let lock = NSLock()
    private var entry: Entry?

    func store(_ newEntry: Entry) {
        lock.lock()
        entry = newEntry
        lock.unlock()
    }

    func consumeIfMatching(sourceItemID: UUID) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = entry, current.sourceItemID == sourceItemID else {
            return nil
        }
        entry = nil
        return current
    }

    func clear() {
        lock.lock()
        entry = nil
        lock.unlock()
    }
}

/// Coordinates pre-opening and pre-buffering of the next track (both input source AND decoder)
/// before the current track finishes, enabling sample-accurate zero-gap transitions.
@MainActor
public final class GaplessScheduler {
    private var preparedNext: PreparedTrackSource?
    private var preparationTask: Task<Void, Never>?
    private var preparingItemID: UUID?
    let nextDecoderBox = PreparedNextDecoderBox()

    public init() {}

    public var currentPreparedItemID: UUID? {
        preparedNext?.queueItemID ?? preparingItemID
    }

    public var hasPreparedNext: Bool {
        preparedNext != nil
    }

    /// Evaluates whether the next track in `queue` should be pre-opened and pre-buffered.
    /// When `decoderFactory` is provided, also pre-opens the `PCMTrackDecoder` so the decode
    /// thread can chain Track B's PCM samples immediately behind Track A with a 0-sample gap.
    public func evaluatePrebuffer(
        elapsed: TimeInterval,
        duration: TimeInterval,
        queue: PlaybackQueue,
        providerResolver: @escaping @Sendable (UUID) async -> (any RemoteMediaProvider)?,
        offlineCacheManager: OfflineCacheManager?
    ) {
        evaluatePrebufferInternal(
            elapsed: elapsed,
            duration: duration,
            queue: queue,
            prebufferLeadSeconds: queue.gaplessPreselectThreshold,
            providerResolver: providerResolver,
            offlineCacheManager: offlineCacheManager,
            decoderFactory: nil
        )
    }

    func evaluatePrebufferWithDecoder(
        elapsed: TimeInterval,
        duration: TimeInterval,
        queue: PlaybackQueue,
        prebufferLeadSeconds: TimeInterval = 25.0,
        providerResolver: @escaping @Sendable (UUID) async -> (any RemoteMediaProvider)?,
        offlineCacheManager: OfflineCacheManager?,
        decoderFactory: @escaping @Sendable (Track, BufferedRemoteInputSource) async throws -> any PCMTrackDecoder
    ) {
        evaluatePrebufferInternal(
            elapsed: elapsed,
            duration: duration,
            queue: queue,
            prebufferLeadSeconds: prebufferLeadSeconds,
            providerResolver: providerResolver,
            offlineCacheManager: offlineCacheManager,
            decoderFactory: decoderFactory
        )
    }

    private func evaluatePrebufferInternal(
        elapsed: TimeInterval,
        duration: TimeInterval,
        queue: PlaybackQueue,
        prebufferLeadSeconds: TimeInterval,
        providerResolver: @escaping @Sendable (UUID) async -> (any RemoteMediaProvider)?,
        offlineCacheManager: OfflineCacheManager?,
        decoderFactory: (@Sendable (Track, BufferedRemoteInputSource) async throws -> any PCMTrackDecoder)?
    ) {
        guard let currentItem = queue.currentItem, duration > 0 else {
            invalidatePrepared()
            return
        }
        let remaining = max(0, duration - elapsed)
        let threshold = max(queue.gaplessPreselectThreshold, prebufferLeadSeconds)
        guard remaining <= threshold,
              let nextItem = queue.peekNextItem(forAutoAdvance: true) else {
            invalidatePrepared()
            return
        }

        // Already prepared or currently preparing this exact queue item for this source item.
        if preparedNext?.queueItemID == nextItem.id || preparingItemID == nextItem.id {
            return
        }

        // Queue order changed; discard stale preparation and start for new next item.
        invalidatePrepared()
        preparingItemID = nextItem.id

        let sourceItemID = currentItem.id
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

                let openedDecoder: (any PCMTrackDecoder)?
                if let decoderFactory {
                    openedDecoder = try? await decoderFactory(track, inputSource)
                } else {
                    openedDecoder = nil
                }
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
                        inputSource: inputSource,
                        decoder: openedDecoder
                    )
                    if let openedDecoder {
                        self.nextDecoderBox.store(
                            PreparedNextDecoderBox.Entry(
                                sourceItemID: sourceItemID,
                                queueItemID: itemID,
                                track: track,
                                inputSource: inputSource,
                                decoder: openedDecoder
                            )
                        )
                        AppLogger.shared.step(
                            "Gapless",
                            "Pre-opened next track decoder ready: format=\(track.audioFormat) dur=\(String(format: "%.1f", openedDecoder.durationSeconds))s"
                        )
                    }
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
        nextDecoderBox.clear()
        preparedNext = nil
        preparingItemID = nil
        preparationTask?.cancel()
        preparationTask = nil
        return prepared.inputSource
    }

    /// Clears tracking state after `nextDecoderBox` was already consumed on the decode thread
    /// so `invalidatePrepared()` will NOT close the newly active track's `inputSource`.
    func acknowledgeBoxConsumed(queueItemID: UUID) {
        if preparedNext?.queueItemID == queueItemID {
            preparedNext = nil
        }
        if preparingItemID == queueItemID {
            preparingItemID = nil
        }
        preparationTask?.cancel()
        preparationTask = nil
    }

    /// Cancels any in-flight preparation and closes any unused pre-opened input source.
    public func invalidatePrepared() {
        nextDecoderBox.clear()
        preparationTask?.cancel()
        preparationTask = nil
        preparingItemID = nil
        preparedNext?.inputSource.close()
        preparedNext = nil
    }
}

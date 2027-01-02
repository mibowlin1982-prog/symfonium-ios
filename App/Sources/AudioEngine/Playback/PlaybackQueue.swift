import Core
import Foundation
import Observation

/// Repeat behavior for the playback queue.
public enum RepeatMode: String, Sendable, Codable, CaseIterable, Equatable {
    case off
    case all
    case one
}

/// Shuffle behavior for the playback queue.
public enum ShuffleMode: String, Sendable, Codable, CaseIterable, Equatable {
    /// Plays tracks in their original queue order.
    case off
    /// Shuffles tracks currently inside the queue (album/playlist).
    case queue
    /// Keeps the current track playing and populates upcoming tracks with similar genre/artist songs from the library.
    case smart
}

/// An individual entry in `PlaybackQueue`, allowing duplicate tracks with distinct identities.
public struct QueueItem: Sendable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let track: Track
    public let isUpNextInjected: Bool

    public init(id: UUID = UUID(), track: Track, isUpNextInjected: Bool = false) {
        self.id = id
        self.track = track
        self.isUpNextInjected = isUpNextInjected
    }
}

/// Manages the active playback queue: shuffle (normal & smart), repeat, drag-reorder, play-next injection,
/// and gapless next-track pre-selection when `<= 15s` remain on the current track.
@MainActor
@Observable
public final class PlaybackQueue {
    /// Default remaining-time threshold (seconds) for pre-opening the next track for gapless transition.
    public static let defaultGaplessPreselectThreshold: TimeInterval = 15.0

    public private(set) var items: [QueueItem] = []
    public private(set) var currentIndex: Int?
    public private(set) var repeatMode: RepeatMode = .off
    public private(set) var shuffleMode: ShuffleMode = .off
    public private(set) var preselectedNextItem: QueueItem?

    /// Convenience flag indicating whether either normal queue shuffle or smart shuffle is active.
    public var isShuffled: Bool {
        shuffleMode != .off
    }

    /// Preserves the unshuffled order so toggling shuffle off restores the original sequence.
    private var unshuffledItems: [QueueItem] = []

    public let gaplessPreselectThreshold: TimeInterval

    /// Called whenever `repeatMode` or `isShuffled` changes so active Cast sessions stay in sync.
    public var onPlaybackModeChanged: (@MainActor (_ repeatMode: RepeatMode, _ isShuffled: Bool) -> Void)?

    public init(gaplessPreselectThreshold: TimeInterval = PlaybackQueue.defaultGaplessPreselectThreshold) {
        self.gaplessPreselectThreshold = max(1.0, gaplessPreselectThreshold)
    }

    public var currentItem: QueueItem? {
        guard let currentIndex, items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    public var currentTrack: Track? {
        currentItem?.track
    }

    public var isEmpty: Bool {
        items.isEmpty
    }

    public var count: Int {
        items.count
    }

    // MARK: - Queue Population & Modification

    /// Replaces the entire queue with `tracks` and sets `currentIndex` to `startIndex`.
    /// By default resets `shuffleMode` and `repeatMode` to `.off` when switching to a new album/playlist/queue.
    public func setQueue(_ tracks: [Track], startIndex: Int = 0, resetPlaybackModes: Bool = true) {
        let modeChanged = resetPlaybackModes && (repeatMode != .off || shuffleMode != .off)
        if resetPlaybackModes {
            repeatMode = .off
            shuffleMode = .off
        }

        let newItems = tracks.map { QueueItem(track: $0) }
        unshuffledItems = newItems
        preselectedNextItem = nil

        guard !newItems.isEmpty else {
            items = []
            currentIndex = nil
            if modeChanged {
                onPlaybackModeChanged?(repeatMode, isShuffled)
            }
            return
        }

        let clampedStart = min(max(0, startIndex), newItems.count - 1)
        if shuffleMode != .off {
            let anchor = newItems[clampedStart]
            var rest = newItems
            rest.remove(at: clampedStart)
            rest.shuffle()
            items = [anchor] + rest
            currentIndex = 0
        } else {
            items = newItems
            currentIndex = clampedStart
        }

        if modeChanged {
            onPlaybackModeChanged?(repeatMode, isShuffled)
        }
    }

    /// Appends tracks to the end of the queue.
    public func enqueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let newItems = tracks.map { QueueItem(track: $0) }
        items.append(contentsOf: newItems)
        unshuffledItems.append(contentsOf: newItems)
        if currentIndex == nil {
            currentIndex = 0
        }
    }

    /// Injects a single track immediately after the current track (Play Next).
    public func playNext(_ track: Track) {
        playNext([track])
    }

    /// Injects tracks immediately after the current track (Play Next), preserving their order.
    public func playNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let injected = tracks.map { QueueItem(track: $0, isUpNextInjected: true) }

        let insertionIndex: Int
        if let currentIndex, items.indices.contains(currentIndex) {
            insertionIndex = currentIndex + 1
        } else {
            insertionIndex = 0
        }

        items.insert(contentsOf: injected, at: insertionIndex)

        if let currentID = currentItem?.id,
           let unshuffledIndex = unshuffledItems.firstIndex(where: { $0.id == currentID }) {
            unshuffledItems.insert(contentsOf: injected, at: unshuffledIndex + 1)
        } else {
            unshuffledItems.insert(contentsOf: injected, at: min(insertionIndex, unshuffledItems.count))
        }

        if currentIndex == nil {
            currentIndex = 0
        }
        preselectedNextItem = nil
    }

    /// Drag-reorders items using SwiftUI `List.onMove` semantics.
    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !items.isEmpty else { return }
        let currentID = currentItem?.id
        items.move(fromOffsets: source, toOffset: destination)
        if let currentID {
            currentIndex = items.firstIndex(where: { $0.id == currentID })
        }
        if shuffleMode == .off {
            unshuffledItems = items
        }
        preselectedNextItem = nil
    }

    /// Moves a single item from `sourceIndex` to `destinationIndex` (0-based target index after removal).
    public func move(from sourceIndex: Int, to destinationIndex: Int) {
        guard items.indices.contains(sourceIndex),
              destinationIndex >= 0,
              destinationIndex < items.count,
              sourceIndex != destinationIndex else {
            return
        }
        let currentID = currentItem?.id
        let item = items.remove(at: sourceIndex)
        items.insert(item, at: destinationIndex)
        if let currentID {
            currentIndex = items.firstIndex(where: { $0.id == currentID })
        }
        if shuffleMode == .off {
            unshuffledItems = items
        }
        preselectedNextItem = nil
    }

    /// Removes the item at `index`, keeping `currentIndex` consistent.
    public func remove(at index: Int) {
        guard items.indices.contains(index) else { return }
        let removed = items.remove(at: index)
        unshuffledItems.removeAll { $0.id == removed.id }

        if items.isEmpty {
            currentIndex = nil
            preselectedNextItem = nil
            return
        }

        if let current = currentIndex {
            if index < current {
                currentIndex = current - 1
            } else if index == current {
                currentIndex = min(current, items.count - 1)
            }
        }
        preselectedNextItem = nil
    }

    /// Clears all items from the queue.
    public func clear() {
        items.removeAll()
        unshuffledItems.removeAll()
        currentIndex = nil
        preselectedNextItem = nil
    }

    // MARK: - Shuffle & Repeat

    public func setRepeatMode(_ mode: RepeatMode) {
        guard mode != repeatMode else { return }
        repeatMode = mode
        preselectedNextItem = nil
        onPlaybackModeChanged?(repeatMode, isShuffled)
    }

    @discardableResult
    public func cycleRepeatMode() -> RepeatMode {
        let next: RepeatMode
        switch repeatMode {
        case .off: next = .all
        case .all: next = .one
        case .one: next = .off
        }
        setRepeatMode(next)
        return next
    }

    public func setShuffleMode(_ mode: ShuffleMode) {
        guard mode != shuffleMode else { return }
        let previousMode = shuffleMode
        shuffleMode = mode
        preselectedNextItem = nil

        guard !items.isEmpty else {
            onPlaybackModeChanged?(repeatMode, isShuffled)
            return
        }

        switch mode {
        case .off:
            let current = currentItem
            if let currentID = current?.id,
               let restoredIndex = unshuffledItems.firstIndex(where: { $0.id == currentID }) {
                items = unshuffledItems
                currentIndex = restoredIndex
            } else if let current {
                // If playback had auto-advanced to a smart-shuffled track outside the original album/playlist,
                // keep the currently playing track at index 0 followed by the restored original sequence.
                items = [current] + unshuffledItems
                currentIndex = 0
            } else {
                items = unshuffledItems
                currentIndex = items.isEmpty ? nil : 0
            }

        case .queue:
            if previousMode == .off {
                unshuffledItems = items
            }
            if let current = currentItem {
                let sourceItems = unshuffledItems.isEmpty ? items : unshuffledItems
                var remaining = sourceItems.filter { $0.id != current.id }
                remaining.shuffle()
                items = [current] + remaining
                currentIndex = 0
            } else {
                items.shuffle()
            }

        case .smart:
            if previousMode == .off {
                unshuffledItems = items
            }
            // Upcoming recommended tracks are injected by `applySmartShuffleTracks(_:)`.
        }

        onPlaybackModeChanged?(repeatMode, isShuffled)
    }

    /// Transitions shuffle through `.off -> .queue -> .smart -> .off`.
    @discardableResult
    public func cycleShuffleMode() -> ShuffleMode {
        let next: ShuffleMode
        switch shuffleMode {
        case .off: next = .queue
        case .queue: next = .smart
        case .smart: next = .off
        }
        setShuffleMode(next)
        return next
    }

    /// Replaces upcoming tracks with smart-shuffled recommendations while preserving `unshuffledItems`
    /// and keeping the currently playing track anchored at index 0.
    public func applySmartShuffleTracks(_ recommendedTracks: [Track]) {
        let wasShuffled = isShuffled
        if shuffleMode == .off {
            unshuffledItems = items
        }
        shuffleMode = .smart
        preselectedNextItem = nil

        guard let current = currentItem else {
            let unique = Self.deduplicatedTracks(recommendedTracks, excluding: [])
            items = unique.map { QueueItem(track: $0) }
            currentIndex = items.isEmpty ? nil : 0
            if !wasShuffled {
                onPlaybackModeChanged?(repeatMode, true)
            }
            return
        }

        let unique = Self.deduplicatedTracks(recommendedTracks, excluding: [current.track.id])
        if !unique.isEmpty {
            items = [current] + unique.map { QueueItem(track: $0) }
            currentIndex = 0
        } else if items.count > 1 {
            // Fallback: keep current queue shuffled if library has no other candidate tracks.
            var remaining = items.filter { $0.id != current.id }
            remaining.shuffle()
            items = [current] + remaining
            currentIndex = 0
        } else {
            items = [current]
            currentIndex = 0
        }

        if !wasShuffled {
            onPlaybackModeChanged?(repeatMode, true)
        }
    }

    public func setShuffled(_ enabled: Bool) {
        setShuffleMode(enabled ? .queue : .off)
    }

    @discardableResult
    public func toggleShuffle() -> Bool {
        if shuffleMode == .off {
            setShuffleMode(.queue)
            return true
        } else {
            setShuffleMode(.off)
            return false
        }
    }

    private static func deduplicatedTracks(_ tracks: [Track], excluding excludedIDs: Set<UUID>) -> [Track] {
        var seen = excludedIDs
        var result: [Track] = []
        result.reserveCapacity(tracks.count)
        for track in tracks where seen.insert(track.id).inserted {
            result.append(track)
        }
        return result
    }

    // MARK: - Navigation & Gapless Pre-Selection

    /// Returns the next item without mutating `currentIndex`.
    /// - Parameter forAutoAdvance: When `true`, `.one` repeats `currentItem`. When `false` (manual skip), `.one` advances to the next track.
    public func peekNextItem(forAutoAdvance: Bool = true) -> QueueItem? {
        guard !items.isEmpty, let currentIndex, items.indices.contains(currentIndex) else {
            return nil
        }

        if forAutoAdvance && repeatMode == .one {
            return items[currentIndex]
        }

        let nextIdx = currentIndex + 1
        if items.indices.contains(nextIdx) {
            return items[nextIdx]
        }

        if repeatMode == .all {
            return items.first
        }

        return nil
    }

    /// Advances `currentIndex` to the next item and returns it, or `nil` if at end with repeat `.off`.
    @discardableResult
    public func advanceToNext(forAutoAdvance: Bool = true) -> QueueItem? {
        guard !items.isEmpty, let currentIndex, items.indices.contains(currentIndex) else {
            return nil
        }

        preselectedNextItem = nil

        if forAutoAdvance && repeatMode == .one {
            return items[currentIndex]
        }

        let nextIdx = currentIndex + 1
        if items.indices.contains(nextIdx) {
            self.currentIndex = nextIdx
            return items[nextIdx]
        }

        if repeatMode == .all {
            self.currentIndex = 0
            return items[0]
        }

        return nil
    }

    /// Moves `currentIndex` to the previous item and returns it.
    @discardableResult
    public func moveToPrevious() -> QueueItem? {
        guard !items.isEmpty, let currentIndex, items.indices.contains(currentIndex) else {
            return nil
        }

        preselectedNextItem = nil

        let prevIdx = currentIndex - 1
        if items.indices.contains(prevIdx) {
            self.currentIndex = prevIdx
            return items[prevIdx]
        }

        if repeatMode == .all {
            let last = items.count - 1
            self.currentIndex = last
            return items[last]
        }

        return items[currentIndex]
    }

    /// Jumps directly to `index`.
    @discardableResult
    public func jump(to index: Int) -> QueueItem? {
        guard items.indices.contains(index) else { return nil }
        currentIndex = index
        preselectedNextItem = nil
        return items[index]
    }

    /// Evaluates whether the next track should be pre-selected for gapless buffering (`remaining <= 15s`).
    /// Clears `preselectedNextItem` if remaining time rises above threshold (e.g. after seeking backward).
    @discardableResult
    public func evaluateGaplessPreselection(elapsed: TimeInterval, duration: TimeInterval) -> QueueItem? {
        guard duration > 0 else {
            preselectedNextItem = nil
            return nil
        }

        let remaining = max(0, duration - elapsed)
        if remaining <= gaplessPreselectThreshold {
            let next = peekNextItem(forAutoAdvance: true)
            preselectedNextItem = next
            return next
        } else {
            preselectedNextItem = nil
            return nil
        }
    }
}

import Foundation
import os

/// Pre-allocated, lock-friendly byte ring buffer safe for Core Audio / render-thread reads.
///
/// Memory is allocated once during `init(capacity:)` and freed in `deinit`. Neither `read`
/// nor `write` performs heap allocations, Swift actor hops, or Objective-C messaging.
public final class RingBuffer: @unchecked Sendable {
    private struct State {
        var head: Int = 0
        var tail: Int = 0
        var count: Int = 0
        var retainedCount: Int = 0
        var isEOF: Bool = false
    }

    public let capacity: Int
    /// Maximum number of already-read bytes kept behind `head` to serve small backward seeks in RAM.
    public let maxRetainedHistory: Int
    private let storage: UnsafeMutableRawBufferPointer
    private let state: OSAllocatedUnfairLock<State>

    /// Creates a ring buffer with a fixed pre-allocated byte capacity.
    /// - Parameters:
    ///   - capacity: Maximum number of bytes the buffer can hold. Must be greater than 0.
    ///   - maxRetainedHistory: Maximum number of recently read bytes retained for `rewind(count:)`.
    ///     Defaults to `0` so all consumed space becomes immediately writable.
    public init(capacity: Int, maxRetainedHistory: Int = 0) {
        precondition(capacity > 0, "RingBuffer capacity must be positive")
        self.capacity = capacity
        self.maxRetainedHistory = min(max(0, maxRetainedHistory), capacity)
        self.storage = UnsafeMutableRawBufferPointer.allocate(
            byteCount: capacity,
            alignment: MemoryLayout<UInt8>.alignment
        )
        self.state = OSAllocatedUnfairLock(initialState: State())
    }

    deinit {
        storage.deallocate()
    }

    /// Number of bytes currently available to read.
    public var availableBytes: Int {
        state.withLock { $0.count }
    }

    /// Number of free bytes currently available to write (excludes unread bytes and retained history).
    public var freeSpace: Int {
        state.withLock { capacity - $0.count - $0.retainedCount }
    }

    /// Number of recently read bytes currently retained behind `head` for `rewind(count:)`.
    public var historyBytes: Int {
        state.withLock { $0.retainedCount }
    }

    /// Whether the buffer currently holds zero bytes.
    public var isEmpty: Bool {
        availableBytes == 0
    }

    /// Whether the buffer has zero free space available for writing.
    public var isFull: Bool {
        freeSpace == 0
    }

    /// Whether the producer has signaled end-of-stream.
    public var isEOF: Bool {
        state.withLock { $0.isEOF }
    }

    /// Marks end-of-stream so consumers know no further bytes will arrive.
    public func markEOF() {
        state.withLock { $0.isEOF = true }
    }

    /// Clears all buffered bytes, retained history, and EOF state without reallocating storage.
    public func reset() {
        state.withLock {
            $0.head = 0
            $0.tail = 0
            $0.count = 0
            $0.retainedCount = 0
            $0.isEOF = false
        }
    }

    private struct SendableRawPointer: @unchecked Sendable {
        let value: UnsafeRawPointer
    }

    private struct SendableMutableRawPointer: @unchecked Sendable {
        let value: UnsafeMutableRawPointer
    }

    /// Writes up to `source.count` bytes into the ring buffer without allocating.
    /// - Returns: The number of bytes actually written (`<= freeSpace`).
    @discardableResult
    public func write(_ source: UnsafeRawBufferPointer) -> Int {
        guard let srcBase = source.baseAddress, !source.isEmpty else {
            return 0
        }
        let sourceCount = source.count
        let wrappedSrc = SendableRawPointer(value: srcBase)

        return state.withLock { state in
            let writable = min(sourceCount, capacity - state.count - state.retainedCount)
            guard writable > 0, let dstBase = storage.baseAddress else {
                return 0
            }

            let firstChunk = min(writable, capacity - state.tail)
            dstBase.advanced(by: state.tail).copyMemory(from: wrappedSrc.value, byteCount: firstChunk)

            let secondChunk = writable - firstChunk
            if secondChunk > 0 {
                dstBase.copyMemory(from: wrappedSrc.value.advanced(by: firstChunk), byteCount: secondChunk)
            }

            state.tail = (state.tail + writable) % capacity
            state.count += writable
            return writable
        }
    }

    /// Convenience overload for writing `Data` into the ring buffer.
    @discardableResult
    public func write(_ data: Data) -> Int {
        data.withUnsafeBytes { write($0) }
    }

    /// Reads up to `requestedCount` bytes into `destination` without heap allocations or actor hops.
    /// Safe to invoke on a Core Audio render thread.
    /// - Returns: The number of bytes actually copied into `destination`.
    @discardableResult
    public func read(into destination: UnsafeMutableRawPointer, count requestedCount: Int) -> Int {
        guard requestedCount > 0 else { return 0 }
        let wrappedDst = SendableMutableRawPointer(value: destination)

        return state.withLock { state in
            let readable = min(requestedCount, state.count)
            guard readable > 0, let srcBase = storage.baseAddress else {
                return 0
            }

            let firstChunk = min(readable, capacity - state.head)
            wrappedDst.value.copyMemory(from: srcBase.advanced(by: state.head), byteCount: firstChunk)

            let secondChunk = readable - firstChunk
            if secondChunk > 0 {
                wrappedDst.value.advanced(by: firstChunk).copyMemory(from: srcBase, byteCount: secondChunk)
            }

            state.head = (state.head + readable) % capacity
            state.count -= readable
            if maxRetainedHistory > 0 {
                state.retainedCount = min(maxRetainedHistory, state.retainedCount + readable)
            }
            return readable
        }
    }

    /// Convenience overload reading into an `UnsafeMutableRawBufferPointer`.
    @discardableResult
    public func read(into destination: UnsafeMutableRawBufferPointer) -> Int {
        guard let base = destination.baseAddress, !destination.isEmpty else {
            return 0
        }
        return read(into: base, count: destination.count)
    }

    /// Non-destructive peek of up to `requestedCount` bytes into `destination`.
    @discardableResult
    public func peek(into destination: UnsafeMutableRawPointer, count requestedCount: Int) -> Int {
        guard requestedCount > 0 else { return 0 }
        let wrappedDst = SendableMutableRawPointer(value: destination)

        return state.withLock { state in
            let readable = min(requestedCount, state.count)
            guard readable > 0, let srcBase = storage.baseAddress else {
                return 0
            }

            let firstChunk = min(readable, capacity - state.head)
            wrappedDst.value.copyMemory(from: srcBase.advanced(by: state.head), byteCount: firstChunk)

            let secondChunk = readable - firstChunk
            if secondChunk > 0 {
                wrappedDst.value.advanced(by: firstChunk).copyMemory(from: srcBase, byteCount: secondChunk)
            }
            return readable
        }
    }

    /// Discards up to `requestedCount` unread bytes from the head of the buffer.
    @discardableResult
    public func skip(count requestedCount: Int) -> Int {
        guard requestedCount > 0 else { return 0 }

        return state.withLock { state in
            let skippable = min(requestedCount, state.count)
            state.head = (state.head + skippable) % capacity
            state.count -= skippable
            if maxRetainedHistory > 0 {
                state.retainedCount = min(maxRetainedHistory, state.retainedCount + skippable)
            }
            return skippable
        }
    }

    /// Rewinds the read cursor backward into retained already-read history without reallocating.
    /// - Returns: The number of bytes actually rewound (`<= historyBytes`).
    @discardableResult
    public func rewind(count requestedCount: Int) -> Int {
        guard requestedCount > 0 else { return 0 }

        return state.withLock { state in
            let rewindable = min(requestedCount, state.retainedCount)
            guard rewindable > 0 else { return 0 }
            state.head = (state.head - rewindable + capacity) % capacity
            state.count += rewindable
            state.retainedCount -= rewindable
            return rewindable
        }
    }

    /// Allocates a `Data` value and reads up to `requestedCount` bytes into it.
    /// Intended for non-render-thread callers and tests.
    public func readData(count requestedCount: Int) -> Data {
        guard requestedCount > 0 else { return Data() }
        var data = Data(count: requestedCount)
        let bytesRead = data.withUnsafeMutableBytes { buffer in
            read(into: buffer)
        }
        if bytesRead < requestedCount {
            data.removeSubrange(bytesRead..<requestedCount)
        }
        return data
    }
}

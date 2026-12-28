import Foundation

/// Carries microphone samples off the real-time audio thread, which may not
/// allocate, encode or wait. One thread writes and one reads.
///
/// The lock guards only the positions, never a copy, so neither side can hold
/// the other up for longer than a few instructions.
public final class CaptureRing: @unchecked Sendable {
    public struct Chunk: Equatable, Sendable {
        public var samples: [Float] = []
        /// The most samples the device handed over at once since the last read.
        public var longestWrite = 0
        /// Samples thrown away since the last read because the ring was full.
        public var dropped = 0
    }

    private let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    /// Totals since creation; the slot is the total modulo `capacity`.
    private var written = 0
    private var consumed = 0
    private var longestWrite = 0
    private var dropped = 0

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    /// Every `stride`-th sample of `source`: one channel of an interleaved
    /// buffer. What does not fit is dropped and counted.
    public func write(_ source: UnsafePointer<Float>, count: Int, stride: Int = 1) {
        guard count > 0 else { return }
        lock.lock()
        let start = written
        let room = capacity - (written - consumed)
        lock.unlock()

        let accepted = min(count, room)
        for index in 0..<accepted {
            storage[(start + index) % capacity] = source[index * stride]
        }

        lock.lock()
        written = start + accepted
        longestWrite = max(longestWrite, count)
        dropped += count - accepted
        lock.unlock()
    }

    public func read() -> Chunk {
        lock.lock()
        let start = consumed
        let available = written - consumed
        var chunk = Chunk(longestWrite: longestWrite, dropped: dropped)
        longestWrite = 0
        dropped = 0
        lock.unlock()

        guard available > 0 else { return chunk }
        let first = start % capacity
        let head = min(available, capacity - first)
        chunk.samples.reserveCapacity(available)
        chunk.samples.append(contentsOf: UnsafeBufferPointer(start: storage + first, count: head))
        chunk.samples.append(contentsOf: UnsafeBufferPointer(start: storage, count: available - head))

        lock.lock()
        consumed = start + available
        lock.unlock()
        return chunk
    }
}

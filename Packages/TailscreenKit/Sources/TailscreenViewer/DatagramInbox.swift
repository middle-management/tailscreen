import Foundation
import TailscreenProtocol

/// Bounded hand-off between the task that reads the UDP socket and the
/// `@MainActor` run loop that feeds `ViewerPipeline`.
///
/// Why: the run loop used to call `recv` itself on the MainActor (the UI
/// thread on both swift-cross-ui hosts), making inbound rate a function of UI
/// responsiveness — measured at 15.6 datagrams/s against a sharer sending
/// hundreds, ~96% loss, blank window. Moving the socket off the actor removes
/// that coupling.
///
/// Bounded so overflow can't grow unbounded in this process; drops the OLDEST
/// datagram, since stale packets ahead of fresh ones just add latency.
///
/// A non-zero `droppedCount` means the *consumer* can't keep up — a
/// different problem from the socket ceiling this replaces.
///
/// Not an `actor`: the MainActor side needs a synchronous drain to keep its
/// own tick cadence; `await`ing an actor would reintroduce a suspension per pass.
///
/// The loop is woken by each datagram rather than polling: a short sleep lasts
/// 15.6 ms or more on Windows, which made incoming voice that uneven.
public final class DatagramInbox: Sendable {
    public struct Datagram: Sendable {
        public let payload: Data
        public let from: String

        public init(payload: Data, from: String) {
            self.payload = payload
            self.from = from
        }
    }

    /// Live datagrams held before overflow starts dropping. ~2048 × 1200B ≈
    /// 2.5MB worst case, about five seconds of a healthy stream.
    public static let defaultCapacity = 2048

    private struct State {
        /// Moving `head` rather than `removeFirst`, which is O(n) per call
        /// and would be on the hot path for every overflow drop.
        var storage: [Datagram] = []
        var head = 0
        var dropped = 0
        var closed = false
        /// The run loop, while it waits. There is only one.
        var waiter: CheckedContinuation<Void, Never>?
        /// Woken with nobody waiting, so the next wait must not sleep.
        var woken = false

        var count: Int { storage.count - head }
    }

    private let capacity: Int
    private let state = Guarded(State())

    public init(capacity: Int = DatagramInbox.defaultCapacity) {
        self.capacity = capacity
    }

    /// Enqueue one datagram. Called from the receive task.
    public func push(_ datagram: Datagram) {
        state.withLock { s in
            guard !s.closed else { return }
            if s.count >= capacity {
                s.head += 1
                s.dropped += 1
            }
            s.storage.append(datagram)
            // Reclaim the consumed prefix past one capacity's worth —
            // amortized O(1), covers a consumer that only partially keeps up.
            if s.head > capacity {
                s.storage.removeFirst(s.head)
                s.head = 0
            }
        }
        wake()
    }

    /// Release the run loop from `wait`, now or the next time it gets there.
    public func wake() {
        let waiter = state.withLock { s in
            defer { s.waiter = nil }
            s.woken = s.waiter == nil
            return s.waiter
        }
        waiter?.resume()
    }

    /// Return once something was pushed since the last wait, or `wake` or
    /// `close` was called. May return with nothing queued. Always gives up the
    /// actor, so a steady stream cannot keep the UI thread to itself.
    public func wait() async {
        let ready = state.withLock { s in
            defer { s.woken = false }
            return s.woken || s.closed
        }
        guard !ready else {
            await Task.yield()
            return
        }
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { s in
                if s.woken || s.closed {
                    s.woken = false
                    return true
                }
                s.waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    /// Take up to `limit` datagrams in arrival order. Called from the MainActor
    /// loop; returns an empty array when nothing is queued.
    public func drain(max limit: Int) -> [Datagram] {
        state.withLock { s in
            let available = s.count
            guard available > 0, limit > 0 else { return [] }
            let take = min(limit, available)
            let out = Array(s.storage[s.head..<(s.head + take)])
            s.head += take
            if s.head == s.storage.count {
                s.storage.removeAll(keepingCapacity: true)
                s.head = 0
            }
            return out
        }
    }

    /// Datagrams discarded on overflow since the session began.
    public var droppedCount: Int {
        state.withLock { $0.dropped }
    }

    /// Live queue depth, for diagnostics.
    public var depth: Int {
        state.withLock { $0.count }
    }

    /// Refuse further pushes and release what's held. The receive task may
    /// still be unwinding its own `recv` when the loop exits; this makes its
    /// last push a no-op instead of a leak.
    public func close() {
        state.withLock { s in
            s.closed = true
            s.storage.removeAll()
            s.head = 0
        }
        wake()
    }
}

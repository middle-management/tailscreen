import Foundation

/// Everything a viewer sends, in order, from its own task.
///
/// Off the main actor whoever starts it: GTK services that a few dozen times a
/// second, so a loop awaiting each send there managed 9 packets a second, and a
/// viewer's voice (50 a second) fell further behind for as long as they talked.
public final class OutboundQueue: Sendable {
    private let datagrams: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    public init() {
        (datagrams, continuation) = AsyncStream<Data>.makeStream()
    }

    /// Never blocks, from any thread.
    public func push(_ datagram: Data) {
        continuation.yield(datagram)
    }

    /// Call once; cancel the returned task to stop.
    public func startSending(
        _ send: @escaping @Sendable (Data) async -> Void
    ) -> Task<Void, Never> {
        let datagrams = self.datagrams
        return Task.detached {
            for await datagram in datagrams { await send(datagram) }
        }
    }

    public func close() {
        continuation.finish()
    }
}

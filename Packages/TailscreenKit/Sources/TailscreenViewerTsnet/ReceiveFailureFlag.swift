import TailscreenProtocol

/// One-way flag the socket-reading task raises when its receive-error budget
/// is spent (see `TsnetTransport.receiveFailureIsFatal`), read synchronously
/// by the `@MainActor` run loop — same cross-task hand-off shape as
/// `DatagramInbox`, for the same suspension-free-read reason.
///
/// Without this, a dead socket's `catch { continue }` never surfaced: the loop
/// kept ticking against an inbox that would never fill again, freezing the
/// viewer on its last frame with a live-looking UI.
final class ReceiveFailureFlag: Sendable {
    private let raised = Guarded(false)

    /// Called from the receive task, once, when the socket is declared dead.
    func raise() {
        raised.withLock { $0 = true }
    }

    /// Polled by the run loop.
    var isRaised: Bool {
        raised.withLock { $0 }
    }
}

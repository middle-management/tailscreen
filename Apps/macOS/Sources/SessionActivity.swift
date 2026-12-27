import Foundation

/// Keeps macOS from napping the app during a call. A sharer spends the call in
/// other apps, so this one looks idle, and App Nap may then slow its timers,
/// which starves sound and everything else on a clock.
@MainActor
final class SessionActivity {
    private var token: NSObjectProtocol?

    func update(isInCall: Bool) {
        if isInCall, token == nil {
            token = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "Screen sharing call")
        } else if !isInCall, let token {
            ProcessInfo.processInfo.endActivity(token)
            self.token = nil
        }
    }
}

/// Why a share's capture was restarted: the `reason` on `capture.restarted`.
/// The app restarts capture on purpose too, so the event alone is not bad news.
/// Raw values are read back from saved bundles; never rename one.
public enum CaptureRestartReason: String, Sendable, CaseIterable {
    case crashed
    /// Alive but delivering nothing, so the watchdog replaced it.
    case stalled
    /// The host's one retry after the crash budget ran out.
    case hostRecovery = "host_recovery"
    case sourceChanged = "source_changed"
    case codecFallback = "codec_fallback"
    case bitDepthFallback = "bit_depth_fallback"

    public var isPlanned: Bool {
        switch self {
        case .crashed, .stalled, .hostRecovery: return false
        case .sourceChanged, .codecFallback, .bitDepthFallback: return true
        }
    }
}

/// Why capture could not go on: the `reason` on `capture.failed`. The shared
/// window being closed, or the user pressing Stop, is not a failure.
public enum CaptureFailureReason: String, Sendable, CaseIterable {
    case startFailed = "start_failed"
    /// Another process holds the platform's capture slot.
    case slotRefused = "slot_refused"
    case permanent
    case crashedRepeatedly = "crashed_repeatedly"
}

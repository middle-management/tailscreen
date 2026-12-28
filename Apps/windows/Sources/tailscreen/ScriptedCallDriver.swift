import TailscreenAudio

#if TAILSCREEN_E2E
import TailscreenE2E
import WGCCaptureKit

#if os(Windows)
import WinSDK
#endif

let scriptedCall = ScriptedCall()

/// Works the hub for `scripts/e2e-calls.sh`, through the same calls its buttons
/// make.
@MainActor
func driveScriptedCall(_ state: AppUIState) {
    guard let call = scriptedCall else { return }
    // Later than launch, as a click is: diagnostics start after the app state.
    Task { @MainActor in
        state.useRelayMap(call.relayMapURL)
        if call.sharesLink { state.startSharing() }
        if let token = call.joinToken { state.joinShare(token: token) }
        var marked: Set<String> = []
        func markOnce(_ name: String, _ text: String) {
            if marked.insert(name).inserted { call.mark(name, text) }
        }
        while !call.shouldEnd {
            if let token = state.sharing.linkToken { markOnce("token", token) }
            if let problem = state.shareDetail { markOnce("share-problem", problem) }
            if !state.detail.isEmpty { markOnce("problem", state.detail) }
            if state.frameGeneration > 0 { markOnce("first-frame", "") }
            for guest in state.sharing.pendingViewers {
                state.approveGuest(guest.id)
                markOnce("joined", "")
            }
            if call.speaks {
                if state.sharing.micAvailable, !state.sharing.micOn { state.toggleShareMic() }
                if state.micAvailable, !state.micOn { state.toggleMic() }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        call.end()
    }
}

/// The main display, in place of a picker nobody is there to click.
func scriptedCaptureTarget() throws -> WGC.CaptureItem? {
    #if os(Windows)
    guard let monitor = MonitorFromPoint(POINT(x: 0, y: 0), DWORD(MONITOR_DEFAULTTOPRIMARY))
    else { return nil }
    return try WGC.CaptureItem.forMonitor(UnsafeMutableRawPointer(monitor))
    #else
    return nil
    #endif
}
#endif

func makeMicrophone() -> MicrophoneCapturing {
    #if TAILSCREEN_E2E
    if let call = scriptedCall, call.speaks { return call.makeMicrophone() }
    #endif
    return makeWASAPIMicrophone()
}

import TailscreenViewerCore

import protocol TailscreenAudio.MicrophoneCapturing

#if TAILSCREEN_E2E
import TailscreenE2E

let gScriptedCall = ScriptedCall()

/// Works the hub for `scripts/e2e-calls.sh`, through the same calls its buttons
/// make. Call once the hub is wired.
@MainActor
func driveScriptedCall() {
    guard let call = gScriptedCall else { return }
    // Later than launch, as a click is: diagnostics start after the hub is wired.
    Task { @MainActor in
        gSharer.relayMapURL = call.relayMapURL
        if call.sharesLink { gSharer.startSharing() }
        if let token = call.joinToken { gJoinShare?(token) }
        var marked: Set<String> = []
        func markOnce(_ name: String, _ text: String) {
            if marked.insert(name).inserted { call.mark(name, text) }
        }
        while !call.shouldEnd {
            if let token = gSharer.linkToken { markOnce("token", token) }
            if gUIState.sessionPhase == .viewing {
                markOnce("first-frame", "\(gUIState.videoWidth)x\(gUIState.videoHeight)")
            }
            for guest in gSharer.pendingViewers {
                gSharer.approve(guest.id)
                markOnce("joined", "")
            }
            if call.speaks {
                if gSharer.micAvailable, !gSharer.micOn { gSharer.toggleMic() }
                if gUIState.micAvailable, !gUIState.micOn { gVoice.toggle() }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        call.end()
    }
}
#endif

func makeMicrophone() throws -> MicrophoneCapturing {
    #if TAILSCREEN_E2E
    if let call = gScriptedCall, call.speaks { return call.makeMicrophone() }
    #endif
    return try makeALSAMicrophone()
}

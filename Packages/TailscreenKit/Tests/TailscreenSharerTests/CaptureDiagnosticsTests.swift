import Foundation
import TailscreenProtocol
import XCTest

@testable import TailscaleKit
@testable import TailscreenSharer

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// That a sharer writes down losing its capture or its socket. Drives a real
/// link-only server over a local socket pair, with a fake capture backend.
final class CaptureDiagnosticsTests: XCTestCase {

    private final class FakeCapture: CaptureEncoding, @unchecked Sendable {
        var onAccessUnit: ((Data, Bool) -> Void)?
        var onAudioAccessUnit: ((Data) -> Void)?
        var onParameterSets: ((CodecParameterSets) -> Void)?
        var onEncoderResolution: ((Int, Int) -> Void)?
        var onPreviewImage: ((Data) -> Void)?
        var onUnexpectedExit: ((String) -> Void)?
        var onUserStopped: (() -> Void)?
        var onActivity: (() -> Void)?
        let refusesToStart: Bool

        init(refusesToStart: Bool) { self.refusesToStart = refusesToStart }

        func start(selectionData: Data, forceH264: Bool, qualityEnv: [String: String]) throws {
            if refusesToStart { throw CocoaError(.featureUnsupported) }
        }
        func stop() async {}
        func requestKeyframe() {}
        func setBitrate(_ bps: Int) {}
        func setAudioEnabled(_ on: Bool) {}
        func setFrameInterval(_ fps: Int) {}
    }

    private struct Rig {
        var server: TailscaleScreenShareServer
        var recorder: DiagnosticsRecorder
        var listener: PacketListener
        var captures: Guarded<[FakeCapture]>
        /// The far end of the server's socket; -1 once closed.
        var peer: Int32

        func events(_ name: DiagnosticEventName) -> [DiagnosticEvent] {
            recorder.events().filter { $0.name == name.rawValue }
        }
        func reasons(_ name: DiagnosticEventName) -> [DiagnosticValue?] {
            events(name).map { $0.fields["reason"] }
        }
        func start() async throws {
            try await server.startGuestOnly(
                filterData: Data("{}".utf8), guestPacketListener: listener)
        }
        func crash(_ reason: String) {
            captures.withLock { $0.last }?.onUnexpectedExit?(reason)
        }
    }

    private func makeRig(refusesToStart: Bool = false, deadSocket: Bool = false) throws -> Rig {
        var fds: [Int32] = [0, 0]
        #if canImport(Glibc)
        let kind = Int32(SOCK_STREAM.rawValue)
        #else
        let kind = SOCK_STREAM
        #endif
        guard socketpair(AF_UNIX, kind, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        if deadSocket { close(fds[1]) }

        let captures = Guarded<[FakeCapture]>([])
        let server = TailscaleScreenShareServer(
            captureFactory: {
                let capture = FakeCapture(refusesToStart: refusesToStart)
                captures.withLock { $0.append(capture) }
                return capture
            }, inputInjector: nil)
        let recorder = DiagnosticsRecorder(defaultRole: .app, deviceLabel: "test", enabled: true)
        server.recorder = recorder
        return Rig(
            server: server, recorder: recorder,
            listener: PacketListener(adopting: fds[0], handle: 0, address: "test"),
            captures: captures, peer: deadSocket ? -1 : fds[1])
    }

    private func finish(_ rig: Rig) async {
        await rig.server.stop()
        if rig.peer >= 0 { close(rig.peer) }
    }

    private func waitUntil(_ what: String, seconds: Double = 5, _ met: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !met() {
            guard Date() < deadline else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testCrashesAreRecordedAsRestartsUntilTheBudgetRunsOut() async throws {
        let rig = try makeRig()
        try await rig.start()
        XCTAssertEqual(rig.events(.captureRestarted).count, 0, "a first start is not a restart")

        for count in 1...TailscaleScreenShareServer.maxHelperCrashesPerWindow {
            rig.crash("exit 11")
            try await waitUntil("restart \(count)") { rig.events(.captureRestarted).count == count }
        }
        XCTAssertEqual(rig.events(.captureFailed).count, 0)
        rig.crash("exit 11")
        XCTAssertEqual(rig.reasons(.captureFailed), ["crashed_repeatedly"])
        XCTAssertTrue(rig.reasons(.captureRestarted).allSatisfy { $0 == "crashed" })
        XCTAssertEqual(rig.events(.captureFailed).first?.fields["detail"], "exit 11")
        await finish(rig)
    }

    func testChangingSourceIsAPlannedRestart() async throws {
        let rig = try makeRig()
        try await rig.start()
        _ = try await rig.server.changeSource(filterData: Data("{}".utf8))
        XCTAssertEqual(rig.reasons(.captureRestarted), ["source_changed"])
        XCTAssertEqual(rig.events(.captureRestarted).first?.severity, .info)
        await finish(rig)
    }

    func testARefusedStartIsRecorded() async throws {
        let rig = try makeRig(refusesToStart: true)
        do {
            try await rig.start()
            XCTFail("the start should have thrown")
        } catch {}
        XCTAssertEqual(rig.reasons(.captureFailed), ["start_failed"])
        await finish(rig)
    }

    func testCaptureDyingAfterStopIsNotAFailure() async throws {
        let rig = try makeRig()
        try await rig.start()
        await finish(rig)
        rig.crash("exit 15")
        XCTAssertEqual(rig.events(.captureFailed).count, 0)
        XCTAssertEqual(rig.events(.captureRestarted).count, 0)
    }

    func testADeadSocketIsRecordedAsEndingTheShare() async throws {
        let rig = try makeRig(deadSocket: true)
        rig.server.receiveRetryDelayNsForTesting = 1_000_000
        try await rig.start()
        try await waitUntil("the loop to give up") {
            !rig.events(.receiveLoopFailed).isEmpty
        }
        let event = try XCTUnwrap(rig.events(.receiveLoopFailed).first)
        XCTAssertEqual(event.role, .sharer)
        XCTAssertEqual(event.fields["guest"], true)
        XCTAssertEqual(event.fields["share_ended"], true)
        await finish(rig)
    }
}

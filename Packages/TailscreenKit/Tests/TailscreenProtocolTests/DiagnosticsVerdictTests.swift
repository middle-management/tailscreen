import Foundation
import XCTest

@testable import TailscreenProtocol

/// `DiagnosticsVerdict`: the shapes real reports took must fail, a clean call
/// must pass, and missing data must do neither.
final class DiagnosticsVerdictTests: XCTestCase {

    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private let addr: DiagnosticValue = "100.64.0.3:5000"

    private typealias Fields = [String: DiagnosticValue]
    private struct Entry {
        var name: DiagnosticEventName
        var role: DiagnosticRole
        var fields: Fields = [:]
        var session: UInt32 = 0
        var at: TimeInterval = 0
    }

    private func bundle(_ device: String, _ entries: [Entry]) -> DiagnosticsBundle {
        let events = entries.enumerated().map { index, entry in
            DiagnosticEvent(
                seq: UInt64(index + 1), monotonicNs: UInt64(entry.at * 1e9),
                wallClock: epoch.addingTimeInterval(entry.at), session: entry.session,
                role: entry.role, category: entry.name.category, name: entry.name.rawValue,
                severity: entry.name.defaultSeverity, fields: entry.fields)
        }
        return DiagnosticsBundle.make(
            from: DiagnosticsSnapshot(
                role: .app, deviceLabel: device, wasRecording: true, startedAt: epoch,
                droppedCount: 0, events: events),
            environment: DiagnosticsEnvironment(
                platform: "test", appVersion: "0.10.0-rc.18", commit: "abc1234",
                configuration: "release", architecture: "arm64", deviceLabel: device),
            exportedAt: epoch.addingTimeInterval(500))
    }

    private func viewer(
        ssrc: Int64 = 2, session: UInt32 = 0, at: TimeInterval = 0, windows: Int = 12,
        serverCaps: DiagnosticValue = "nack|rr|fec", transport: Fields = [:]
    ) -> [Entry] {
        let row: Fields = [
            "video_packets": 900, "aus": 150, "frames": 150, "frames_total": 900,
            "loss_q8": 0, "rtt_ms": 40
        ]
        return [
            Entry(name: .helloSent, role: .viewer, session: session, at: at),
            Entry(
                name: .helloAckReceived, role: .viewer,
                fields: ["ssrc": .int(ssrc), "server_caps": serverCaps], session: session, at: at),
            Entry(
                name: .decodeFirstFrame, role: .viewer, fields: ["ms_since_ack": 400],
                session: session, at: at)
        ]
            + (0..<windows).map { index in
                Entry(
                    name: .transportSummary, role: .viewer,
                    fields: row.merging(transport) { $1 }, session: session,
                    at: at + Double(index + 1) * 5)
            }
    }

    private func sharer(
        ssrc: Int64 = 2, session: UInt32 = 0, at: TimeInterval = 0,
        serverCaps: DiagnosticValue = "nack|rr|fec"
    ) -> [Entry] {
        [
            Entry(
                name: .helloReceived, role: .sharer, fields: ["addr": addr], session: session, at: at),
            Entry(
                name: .helloAckSent, role: .sharer,
                fields: ["addr": addr, "ssrc": .int(ssrc), "server_caps": serverCaps],
                session: session, at: at)
        ]
    }

    private func audio(_ count: Int, _ fields: Fields) -> [Entry] {
        let clean: Fields = [
            "underruns": 0, "overruns": 0, "concealed": 0, "clamped": 0, "sys_clamped": 0
        ]
        return (0..<count).map { _ in
            Entry(name: .audioSummary, role: .app, fields: clean.merging(fields) { $1 })
        }
    }

    private func failures(_ report: DiagnosticsVerdict.Report) -> [String] {
        report.findings.filter(\.isFailure).map(\.message)
    }

    // MARK: - Good calls

    func testACleanPairPassesWithNothingToSay() {
        let report = DiagnosticsVerdict.evaluate([
            bundle("sharer", sharer() + sharerRoundTrips([40, 42]) + audio(12, [:])),
            bundle("viewer", viewer() + audio(12, [:]))
        ])
        XCTAssertEqual(report.outcome, .pass, DiagnosticsVerdict.render(report))
        XCTAssertEqual(report.findings, [])
        XCTAssertEqual(report.notJudged, [])
    }

    /// One bad window in a long call is a hiccup, not a bad call.
    func testOneBadWindowDoesNotFailACall() {
        let report = DiagnosticsVerdict.evaluate([
            bundle("viewer", viewer() + audio(23, [:]) + audio(1, ["underruns": 40]))
        ])
        XCTAssertEqual(report.outcome, .pass, DiagnosticsVerdict.render(report))
        XCTAssertEqual(report.findings, [])
    }

    // MARK: - Shapes that were reported as "it is bad"

    /// rc.16: nothing lost, but 550 frames dropped and 327 underruns over 24
    /// windows. Every network number was clean.
    func testBurstStarvedAudioFailsOnACleanNetwork() {
        let report = DiagnosticsVerdict.evaluate([
            bundle("sharer", sharer() + audio(24, ["underruns": 14, "overruns": 23])),
            bundle("viewer", viewer())
        ])
        XCTAssertEqual(report.outcome, .fail)
        XCTAssertEqual(
            failures(report),
            [
                "sound ran dry in 24 of 24 windows",
                "sound that had arrived was thrown away in 24 of 24 windows"
            ])
        XCTAssertTrue(report.findings.allSatisfy { $0.device == "sharer" })
    }

    /// rc.15: one lost HELLO left a session running with every negotiated
    /// feature off, and nothing said so.
    func testALostHelloThatLeftFeaturesOffFails() {
        let report = DiagnosticsVerdict.evaluate([
            bundle("sharer", sharer(serverCaps: "none (legacy ack)")),
            bundle("viewer", viewer(serverCaps: "none"))
        ])
        XCTAssertEqual(report.outcome, .fail)
        XCTAssertTrue(failures(report)[0].contains("without its features"), "\(report)")
    }

    func testAHandshakeThatRecoveredIsNotFlagged() {
        let first = sharer(serverCaps: "none (legacy ack)")
        let report = DiagnosticsVerdict.evaluate([
            bundle("sharer", first + sharer(at: 1)), bundle("viewer", viewer())
        ])
        XCTAssertEqual(report.findings, [])
    }

    func testCaptureFailureFailsAndNamesItsReason() {
        let failed = Entry(name: .captureFailed, role: .sharer, fields: ["reason": "slot_refused"])
        XCTAssertEqual(
            failures(DiagnosticsVerdict.evaluate([bundle("s", [failed])])),
            ["screen capture failed (slot_refused)"], "even when no viewer ever joined")
    }

    func testOnlyUnplannedRestartsAreFlagged() {
        for reason in CaptureRestartReason.allCases {
            let restart = Entry(
                name: .captureRestarted, role: .sharer, fields: ["reason": .string(reason.rawValue)])
            let report = DiagnosticsVerdict.evaluate([
                bundle("s", sharer() + [restart]), bundle("v", viewer())
            ])
            XCTAssertEqual(report.findings.isEmpty, reason.isPlanned, reason.rawValue)
            XCTAssertEqual(report.outcome, .pass, "a recovered restart only warns")
        }
    }

    func testADeadSocketFailsUnlessTheShareSurvivedIt() {
        let dead: (Bool) -> [DiagnosticsBundle] = { ended in
            [
                self.bundle(
                    "s",
                    self.sharer() + [
                        Entry(
                            name: .receiveLoopFailed, role: .sharer,
                            fields: ["share_ended": .bool(ended)])
                    ]), self.bundle("v", self.viewer())
            ]
        }
        XCTAssertEqual(DiagnosticsVerdict.evaluate(dead(true)).outcome, .fail)
        let survived = DiagnosticsVerdict.evaluate(dead(false))
        XCTAssertEqual(survived.outcome, .pass)
        XCTAssertEqual(survived.findings.count, 1)
    }

    func testAFreezeNeedsVideoStillArriving() {
        let frozen = viewer(transport: ["frames": 0])
        XCTAssertEqual(
            failures(DiagnosticsVerdict.evaluate([bundle("v", frozen)])),
            ["the picture froze while video was still arriving in 12 of 12 windows"])

        let still = viewer(transport: ["frames": 0, "aus": 0, "video_packets": 0])
        let report = DiagnosticsVerdict.evaluate([bundle("v", still)])
        XCTAssertEqual(failures(report), [])
        XCTAssertTrue(report.notJudged.contains { $0.contains("a still screen") }, "\(report)")
    }

    func testLossFails() {
        XCTAssertEqual(
            failures(DiagnosticsVerdict.evaluate([bundle("v", viewer(transport: ["loss_q8": 26]))])),
            ["over 3% of video was lost for good in 12 of 12 windows"])
    }

    private func sharerRoundTrips(_ values: [Int64]) -> [Entry] {
        values.map {
            Entry(
                name: .transportSummary, role: .sharer, fields: ["addr": addr, "rtt_ms": .int($0)])
        }
    }

    private func gradeRoundTrips(_ values: [Int64]) -> DiagnosticsVerdict.Report {
        DiagnosticsVerdict.evaluate([
            bundle("s", sharer() + sharerRoundTrips(values)), bundle("v", viewer())
        ])
    }

    /// Residual loss stays low while this happens, so nothing else catches it.
    func testLossAnsweredWithWholePicturesFails() {
        let flood = DiagnosticsVerdict.evaluate([
            bundle("a", viewer(transport: ["plis_sent": 30, "loss_q8": 0]))
        ])
        XCTAssertEqual(
            failures(flood), ["the picture kept having to be sent again in full in 12 of 12 windows"])
        let normal = DiagnosticsVerdict.evaluate([bundle("a", viewer(transport: ["plis_sent": 1]))])
        XCTAssertEqual(normal.findings, [])
    }

    func testLagIsJudgedFromTheSharersMeasurement() {
        XCTAssertEqual(
            failures(gradeRoundTrips([0, 640, 610, 700])),
            ["the round trip never dropped below 610 ms"])
        XCTAssertEqual(gradeRoundTrips([40, 45, 52]).findings, [])
    }

    /// Recorded from a zero-loss loopback call by the build that reported
    /// holding time as round trip.
    func testSpikesFromTheHoldingTimeBugDoNotReadAsLag() {
        let recorded: [Int64] = [232, 109, 922, 750, 714, 492, 3, 934, 0, 468]
        XCTAssertEqual(gradeRoundTrips(recorded).findings, [])
    }

    /// Zero is "never measured", and the viewer's own number is a placeholder.
    func testAnUnmeasuredRoundTripIsNotReportedAsFast() {
        for report in [
            gradeRoundTrips([0, 0, 0]), DiagnosticsVerdict.evaluate([bundle("v", viewer())])
        ] {
            XCTAssertTrue(report.notJudged.contains { $0.hasPrefix("lag:") }, "\(report)")
        }
    }

    func testSilentMicrophoneFailsButMutedDoesNot() {
        let row: (Bool, DiagnosticValue) -> [Entry] = { muted, peak in
            (0..<6).map { _ in
                Entry(
                    name: .audioUplinkSummary, role: .app,
                    fields: ["muted": .bool(muted), "peak_level": peak])
            }
        }
        // 0.0 is written to JSON as 0 and reads back as an integer.
        XCTAssertEqual(
            failures(DiagnosticsVerdict.evaluate([bundle("v", viewer() + row(false, .int(0)))])),
            ["the microphone was on but delivered silence in 6 of 6 windows"])
        XCTAssertEqual(
            failures(DiagnosticsVerdict.evaluate([bundle("v", viewer() + row(true, 0.0))])), [])
    }

    // MARK: - Calls that never connected

    func testAnUnansweredViewerNamesTheSideThatNeverHeardIt() {
        let hello = Entry(name: .helloSent, role: .viewer)
        let other = Entry(name: .viewerAdmitted, role: .sharer, fields: ["addr": "100.64.0.9:1"])
        let report = DiagnosticsVerdict.evaluate([
            bundle("sharer-mac", [other]), bundle("viewer-mac", [hello, hello, hello])
        ])
        XCTAssertEqual(failures(report), ["sharer-mac never got the HELLO (attempts: 3)"])
    }

    /// Two instances on one machine record the same device name.
    func testTheOtherSideIsFoundWhenBothShareADeviceName() {
        let report = DiagnosticsVerdict.evaluate([
            bundle("mac", [Entry(name: .viewerAdmitted, role: .sharer)]),
            bundle("mac", [Entry(name: .helloSent, role: .viewer)])
        ])
        XCTAssertEqual(failures(report), ["mac never got the HELLO (attempts: 1)"])
    }

    func testAnUnapprovedViewerSaysSo() {
        let report = DiagnosticsVerdict.evaluate([
            bundle(
                "v",
                [
                    Entry(name: .helloSent, role: .viewer),
                    Entry(name: .helloPendingReceived, role: .viewer)
                ])
        ])
        XCTAssertEqual(failures(report), ["this viewer waited for approval and was never let in"])
    }

    // MARK: - Not enough to judge

    func testNothingRecordedIsInconclusiveNotAPass() {
        XCTAssertEqual(DiagnosticsVerdict.evaluate([]).outcome, .inconclusive)
        XCTAssertEqual(DiagnosticsVerdict.evaluate([bundle("v", [])]).outcome, .inconclusive)
        XCTAssertEqual(
            DiagnosticsVerdict.evaluate([bundle("v", viewer(windows: 1))]).outcome, .inconclusive)
    }

    func testASharerAloneCannotPassThePicture() {
        let report = DiagnosticsVerdict.evaluate([bundle("s", sharer() + audio(12, [:]))])
        XCTAssertEqual(report.outcome, .inconclusive)
        XCTAssertTrue(report.notJudged.contains { $0.hasPrefix("video:") })
    }

    func testMissingAudioIsNamedOnAPass() {
        let report = DiagnosticsVerdict.evaluate([bundle("v", viewer())])
        XCTAssertEqual(report.outcome, .pass)
        XCTAssertTrue(report.notJudged.contains { $0.hasPrefix("audio:") })
    }

    // MARK: - Picking the call

    /// SSRCs restart per share, so an old call's number matches a new one.
    func testGradesTheLatestSharedCallDespiteReusedSSRCs() throws {
        let bad: Fields = ["loss_q8": 200]
        let viewerBundle = bundle(
            "viewer", viewer(session: 1, transport: bad) + viewer(session: 2, at: 3600))
        let sharerBundle = bundle("sharer", sharer(session: 4) + sharer(session: 5, at: 3600))

        let pairing = try XCTUnwrap(
            DiagnosticsVerdict.pair(viewer: viewerBundle, sharer: sharerBundle))
        XCTAssertEqual(pairing.viewerSession, 2)
        XCTAssertEqual(pairing.sharerSession, 5)
        XCTAssertEqual(
            DiagnosticsVerdict.evaluate([viewerBundle, sharerBundle]).outcome, .pass)
    }

    func testAMatchingSSRCFromAnotherHourIsNotTheSameCall() {
        XCTAssertNil(
            DiagnosticsVerdict.pair(
                viewer: bundle("v", viewer()), sharer: bundle("s", sharer(at: 3600))))
    }

    /// Another viewer's trouble belongs to another call.
    func testAnotherViewersTimeoutIsLeftOut() {
        let timeout: (DiagnosticValue) -> Entry = { addr in
            Entry(
                name: .viewerDisconnected, role: .sharer,
                fields: ["addr": addr, "reason": "idle_timeout"])
        }
        let other = DiagnosticsVerdict.evaluate([
            bundle("s", sharer() + [timeout("100.64.0.9:1")]), bundle("v", viewer())
        ])
        XCTAssertEqual(failures(other), [])
        let ours = DiagnosticsVerdict.evaluate([
            bundle("s", sharer() + [timeout(addr)]), bundle("v", viewer())
        ])
        XCTAssertEqual(failures(ours), ["a viewer went silent and was timed out"])
    }

    // MARK: - Rendering

    func testTheVerdictSurvivesTheFileFormatAndLeadsTheOutput() throws {
        let original = bundle("v", viewer() + audio(12, ["underruns": 9]))
        let parsed = try DiagnosticsBundle.parse(jsonLines: try original.jsonLines())
        let text = DiagnosticsVerdict.render(DiagnosticsVerdict.evaluate([parsed]))
        XCTAssertTrue(text.hasPrefix("FAIL: 1 problem\n"), text)
        XCTAssertTrue(text.contains("[v] sound ran dry in 12 of 12 windows"), text)
    }
}

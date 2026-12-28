import XCTest

@testable import TailscreenE2E

final class ScriptedCallTests: XCTestCase {
    func testDoesNothingUnlessAScriptIsDriving() {
        XCTAssertNil(ScriptedCall(environment: [:]))
        XCTAssertNil(
            ScriptedCall(environment: [
                "TAILSCREEN_AUTOSTART_SHARE": "link", "TAILSCREEN_AUTOSTART_MIC": "1"
            ]))
        XCTAssertNil(ScriptedCall(environment: ["TAILSCREEN_E2E_CONTROL_DIR": ""]))
    }

    func testReadsBothRoles() throws {
        let sharer = try XCTUnwrap(
            ScriptedCall(environment: [
                "TAILSCREEN_E2E_CONTROL_DIR": "/c", "TAILSCREEN_AUTOSTART_SHARE": "link",
                "TAILSCREEN_E2E_RELAY_MAP_URL": "http://relay", "TAILSCREEN_AUTOSTART_MIC": "1"
            ]))
        XCTAssertTrue(sharer.sharesLink)
        XCTAssertTrue(sharer.speaks)
        XCTAssertNil(sharer.joinToken)
        XCTAssertEqual(sharer.relayMapURL, "http://relay")

        let viewer = try XCTUnwrap(
            ScriptedCall(environment: [
                "TAILSCREEN_E2E_CONTROL_DIR": "/c", "TAILSCREEN_AUTOJOIN_LINK": "token"
            ]))
        XCTAssertFalse(viewer.sharesLink)
        XCTAssertFalse(viewer.speaks)
        XCTAssertEqual(viewer.joinToken, "token")
    }

    func testMarksAndEndsThroughFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("scripted-call-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let call = try XCTUnwrap(
            ScriptedCall(environment: ["TAILSCREEN_E2E_CONTROL_DIR": directory.path]))

        call.mark("token", "abc")
        XCTAssertEqual(
            try String(contentsOf: directory.appendingPathComponent("token"), encoding: .utf8),
            "abc")
        XCTAssertFalse(call.shouldEnd)
        call.mark("end")
        XCTAssertTrue(call.shouldEnd)
    }

    func testALateToneReadLosesNoTime() throws {
        var now: UInt64 = 1_000
        let tone = ToneSource(clock: { now }, sleep: { now += $0 })
        XCTAssertEqual(try tone.readPCM().samples.count, 480)
        now += 35_000_000
        XCTAssertEqual(try tone.readPCM().samples.count, 480 * 3)
        XCTAssertEqual(try tone.readPCM().samples.count, 480)
    }

    func testSurvivesATimeThatPassesBetweenTwoLooksAtTheClock() throws {
        var now: UInt64 = 0
        let tone = ToneSource(
            clock: {
                now += 3_000_000
                return now
            }, sleep: { _ in })
        XCTAssertEqual(try tone.readPCM().samples.count, 480)
    }

    func testTheToneIsUnbrokenAcrossReads() throws {
        var now: UInt64 = 0
        let tone = ToneSource(clock: { now }, sleep: { now += $0 })
        let samples = try (0..<10).flatMap { _ in try tone.readPCM().samples }
        let largestStep = zip(samples, samples.dropFirst()).map { abs($1 - $0) }.max() ?? 1
        XCTAssertLessThan(largestStep, 0.3 * 2 * .pi * 440 / 48_000 * 1.01)
        XCTAssertEqual(samples.max() ?? 0, 0.3, accuracy: 0.001)
    }
}

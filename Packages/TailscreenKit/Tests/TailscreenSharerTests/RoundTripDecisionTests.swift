import TailscreenProtocol
import TailscreenSharer
import XCTest

final class RoundTripDecisionTests: XCTestCase {
    private let ping: UInt64 = 5_000_000_000

    private func roundTripMs(elapsedMs: UInt64, heldMs: UInt16, ping: UInt64? = nil) -> UInt64? {
        let report = ReceiverReport(
            fracLostQ8: 0, extHighestSeq: 1, jitterTicks: 0,
            lastPingTs: ping ?? self.ping, delaySincePingMs: heldMs)
        return TailscaleScreenShareServer.roundTripNs(
            report: report, nowNs: self.ping + elapsedMs * 1_000_000
        ).map { $0 / 1_000_000 }
    }

    func testHoldingTimeIsSubtracted() {
        XCTAssertEqual(roundTripMs(elapsedMs: 780, heldMs: 700), 80)
    }

    /// TS-RRP-004. On a fast link this used to read as a 900 ms round trip.
    func testANegativeResultIsDiscarded() {
        XCTAssertNil(roundTripMs(elapsedMs: 900, heldMs: 905))
        XCTAssertNil(roundTripMs(elapsedMs: 900, heldMs: 900))
    }

    /// TS-RRP-003.
    func testNoPingMeansNoRoundTrip() {
        XCTAssertNil(roundTripMs(elapsedMs: 900, heldMs: 0, ping: 0))
    }

    func testAPingFromTheFutureIsDiscarded() {
        XCTAssertNil(roundTripMs(elapsedMs: 0, heldMs: 0))
    }
}

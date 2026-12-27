import TailscreenViewer
import XCTest

final class DecodeStallWatchTests: XCTestCase {
    private let frameNs: UInt64 = 20_000_000

    /// Submit a frame every 20 ms, calling `answer` after each. Returns the
    /// time in ms and the actions of every stall.
    private func run(
        seconds: Int, _ watch: inout DecodeStallWatch, answer: (Int, inout DecodeStallWatch) -> Void = { _, _ in }
    ) -> [(ms: Int, actions: [DecodeRecoveryAction])] {
        var stalls: [(ms: Int, actions: [DecodeRecoveryAction])] = []
        for frame in 0..<(seconds * 50) {
            let actions = watch.submitting(nowNs: 1 + UInt64(frame) * frameNs)
            if !actions.isEmpty { stalls.append((frame * 20, actions)) }
            answer(frame, &watch)
        }
        return stalls
    }

    func testAnAnsweringDecoderNeverStalls() {
        var pictures = DecodeStallWatch()
        XCTAssertTrue(run(seconds: 60, &pictures) { _, watch in watch.notePicture() }.isEmpty)
        var failures = DecodeStallWatch()
        XCTAssertTrue(run(seconds: 60, &failures) { _, watch in watch.noteFailure() }.isEmpty)
    }

    /// Seen on a Mac: one error, then nothing for the rest of the call.
    func testOneErrorThenSilenceIsAStall() {
        var watch = DecodeStallWatch()
        let stalls = run(seconds: 4, &watch) { frame, watch in
            if frame < 50 { watch.notePicture() } else if frame == 50 { watch.noteFailure() }
        }
        XCTAssertEqual(stalls.first?.ms, 3020)
        XCTAssertEqual(stalls.first?.actions, [.recreateSession])
    }

    func testRepeatedStallsTellTheUserAndBackOff() {
        var watch = DecodeStallWatch()
        let stalls = run(seconds: 50, &watch)
        XCTAssertEqual(stalls.map(\.ms), [2000, 4000, 8000, 16000, 32000, 48000])
        XCTAssertEqual(
            stalls.prefix(4).map(\.actions),
            [
                [.recreateSession], [.recreateSession, .signalDegraded], [.recreateSession, .surfaceError],
                [.recreateSession]
            ])
    }

    func testAPictureEndsTheEpisode() {
        var watch = DecodeStallWatch()
        XCTAssertEqual(run(seconds: 5, &watch).count, 2)
        watch.notePicture()
        XCTAssertEqual(run(seconds: 3, &watch).map(\.actions), [[.recreateSession]])
    }

    /// A still screen sends few frames; a slow answer to those is no stall.
    func testFewFramesOverALongTimeAreNoStall() {
        var watch = DecodeStallWatch()
        for frame in 0..<DecodeStallWatch.minUnansweredFrames {
            XCTAssertEqual(watch.submitting(nowNs: 1 + UInt64(frame) * 5_000_000_000), [])
        }
    }

    func testABurstIsNoStall() {
        var watch = DecodeStallWatch()
        for _ in 0..<500 { XCTAssertEqual(watch.submitting(nowNs: 1), []) }
    }
}

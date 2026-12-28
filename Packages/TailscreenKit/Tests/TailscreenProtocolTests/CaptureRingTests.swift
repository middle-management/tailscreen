import Foundation
import XCTest

@testable import TailscreenAudio

final class CaptureRingTests: XCTestCase {
    func testSamplesComeOutOnceAndInOrder() {
        let ring = CaptureRing(capacity: 8)
        ring.write([1, 2, 3], count: 3)
        ring.write([4, 5], count: 2)
        XCTAssertEqual(ring.read(), .init(samples: [1, 2, 3, 4, 5], longestWrite: 3))
        XCTAssertEqual(ring.read(), .init())
        // Wraps around the end of the storage.
        ring.write([6, 7, 8, 9, 10, 11], count: 6)
        XCTAssertEqual(ring.read(), .init(samples: [6, 7, 8, 9, 10, 11], longestWrite: 6))
    }

    func testAFullRingKeepsWhatItHasAndCountsTheRest() {
        let ring = CaptureRing(capacity: 4)
        ring.write([1, 2, 3], count: 3)
        ring.write([4, 5, 6], count: 3)
        XCTAssertEqual(ring.read(), .init(samples: [1, 2, 3, 4], longestWrite: 3, dropped: 2))
        ring.write([7], count: 1)
        XCTAssertEqual(ring.read(), .init(samples: [7], longestWrite: 1))
    }

    func testPicksOneChannelOutOfAnInterleavedBuffer() {
        let ring = CaptureRing(capacity: 8)
        ring.write([1, -1, 2, -2, 3, -3], count: 3, stride: 2)
        XCTAssertEqual(ring.read().samples, [1, 2, 3])
    }

    func testNothingIsLostOrReorderedAcrossThreads() {
        let ring = CaptureRing(capacity: 1_000)
        let total = 200_000
        let writer = Thread {
            var next = 0
            while next < total {
                let count = min(1 + next % 480, total - next)
                let block = (next..<next + count).map(Float.init)
                ring.write(block, count: count)
                next += count
            }
        }
        writer.start()
        var last: Float = -1
        var seen = 0
        let deadline = Date().addingTimeInterval(30)
        while seen < total, Date() < deadline {
            let chunk = ring.read()
            // A slow reader loses samples, but never repeats or swaps them.
            for sample in chunk.samples {
                XCTAssertGreaterThan(sample, last)
                last = sample
            }
            seen += chunk.samples.count + chunk.dropped
        }
        XCTAssertEqual(seen, total)
    }
}

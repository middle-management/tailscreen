import Foundation
import TailscreenProtocol
import XCTest

@testable import TailscreenViewer

final class ThreadedAudioSinkTests: XCTestCase {
    private final class FakeDevice: AudioDevice, Sendable {
        let played = Guarded<[Float]>([])
        let isDry: Bool
        init(isDry: Bool) { self.isDry = isDry }
        var hasRunDry: Bool { isDry }
        func play(_ pcm: [Float]) { played.withLock { $0.append(pcm[0]) } }
    }

    private func waitForCount(_ count: Int, on device: FakeDevice) {
        let deadline = Date(timeIntervalSinceNow: 10)
        while device.played.withLock({ $0.count }) < count, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    private func buffer(_ value: Int) -> [Float] { [Float](repeating: Float(value), count: 960) }

    func testEverythingHeldForTheReserveIsPlayedInOrder() {
        let device = FakeDevice(isDry: true)
        let sink = ThreadedAudioSink(wrapping: device)
        for value in 0..<8 { sink.play(buffer(value)) }
        waitForCount(8, on: device)
        XCTAssertEqual(device.played.withLock { $0 }, (0..<8).map(Float.init))
        sink.stop()
    }

    func testALoneBufferAfterASilenceIsHeldAndThenPlayed() {
        let device = FakeDevice(isDry: true)
        let sink = ThreadedAudioSink(wrapping: device)
        let start = DispatchTime.now().uptimeNanoseconds
        sink.play(buffer(1))
        waitForCount(1, on: device)
        XCTAssertEqual(device.played.withLock { $0 }, [1])
        XCTAssertGreaterThanOrEqual(
            DispatchTime.now().uptimeNanoseconds - start, PlayoutReserve.durationNs)
        sink.stop()
    }

    func testStoppingWhileHoldingPlaysNothing() {
        let device = FakeDevice(isDry: true)
        let sink = ThreadedAudioSink(wrapping: device)
        sink.play(buffer(1))
        sink.stop()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(device.played.withLock { $0 }, [])
    }

    func testManyThreadsLoseNothing() {
        let device = FakeDevice(isDry: false)
        let sink = ThreadedAudioSink(wrapping: device, maxQueuedBuffers: 1_000)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for value in 0..<100 { sink.play([Float(value)]) }
        }
        waitForCount(800, on: device)
        XCTAssertEqual(device.played.withLock { $0.count }, 800)
        sink.stop()
    }
}

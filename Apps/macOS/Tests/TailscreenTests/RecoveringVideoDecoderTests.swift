import CoreVideo
import TailscreenProtocol
import TailscreenViewer
import XCTest

@testable import Tailscreen

/// A decoder that goes silent must be replaced, and nothing may wait on it.
final class RecoveringVideoDecoderTests: XCTestCase {
    private final class FakeWorker: VideoDecodeWorker, @unchecked Sendable {
        var onDecodedFrame: ((CVPixelBuffer) -> Void)?
        var onDecodeFailure: ((VideoCodec) -> Void)?
        var onFrameDecodeFailed: (() -> Void)?
        var onRecoveryAction: ((DecodeRecoveryAction) -> Void)?
        var parameterSets: CodecParameterSets?
        var frames = 0
        var answers = true
        let shutdownStarted = DispatchSemaphore(value: 0)
        /// Holds `shutdown` when the fake is stuck.
        let release = DispatchSemaphore(value: 0)
        private let picture: CVPixelBuffer

        init(picture: CVPixelBuffer) { self.picture = picture }

        func setParameterSets(_ params: CodecParameterSets) { parameterSets = params }
        func decode(data: Data, isKeyframe: Bool) {
            frames += 1
            if answers { deliver() }
        }
        func deliver() { onDecodedFrame?(picture) }
        func shutdown() {
            shutdownStarted.signal()
            if !answers { release.wait() }
        }
    }

    private final class Rig {
        var workers: [FakeWorker] = []
        var nowNs: UInt64 = 1
        /// Whether decoders made from now on answer.
        var newWorkersAnswer = true
        var pictures = 0
        var failures = 0
        var recoveries = 0
        var actions: [DecodeRecoveryAction] = []
        private(set) var decoder: RecoveringVideoDecoder!

        init() throws {
            var made: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &made)
            let picture = try XCTUnwrap(made)
            decoder = RecoveringVideoDecoder(
                makeWorker: { [unowned self] in
                    let worker = FakeWorker(picture: picture)
                    worker.answers = self.newWorkersAnswer
                    self.workers.append(worker)
                    return worker
                },
                nowNs: { [unowned self] in self.nowNs })
            decoder.onDecodedFrame = { [unowned self] _ in self.pictures += 1 }
            decoder.onFrameDecodeFailed = { [unowned self] in self.failures += 1 }
            decoder.onRecoveryAction = { [unowned self] in self.actions.append($0) }
            decoder.onRecovered = { [unowned self] in self.recoveries += 1 }
        }

        deinit { for worker in workers { worker.release.signal() } }

        func feed(seconds: Int) {
            for _ in 0..<(seconds * 50) {
                decoder.decode(data: Data([1]), isKeyframe: false)
                nowNs += 20_000_000
            }
        }
    }

    private let parameters = CodecParameterSets.h264(sps: Data([1]), pps: Data([2]))

    func testASilentDecoderIsReplacedAndThePictureReturns() throws {
        let rig = try Rig()
        rig.decoder.setParameterSets(parameters)
        rig.feed(seconds: 1)
        XCTAssertEqual(rig.pictures, 50)

        // One error, then nothing: how it was seen on a real Mac.
        rig.workers[0].answers = false
        rig.workers[0].onFrameDecodeFailed?()
        rig.feed(seconds: 3)

        XCTAssertEqual(rig.workers.count, 2)
        XCTAssertEqual(rig.actions, [.recreateSession], "the client asks for a keyframe on this")
        XCTAssertEqual(rig.workers[1].parameterSets, parameters)
        XCTAssertEqual(rig.pictures, 50 + rig.workers[1].frames)
        XCTAssertGreaterThan(rig.workers[1].frames, 40)
        XCTAssertEqual(rig.workers[0].shutdownStarted.wait(timeout: .now() + 5), .success)
    }

    func testAReplacedDecoderIsNotHeard() throws {
        let rig = try Rig()
        rig.workers[0].answers = false
        rig.newWorkersAnswer = false
        rig.feed(seconds: 3)
        XCTAssertEqual(rig.workers.count, 2)

        rig.workers[0].deliver()
        rig.workers[0].onFrameDecodeFailed?()
        rig.workers[0].onRecoveryAction?(.surfaceError)
        XCTAssertEqual(rig.pictures, 0)
        XCTAssertEqual(rig.failures, 0)
        XCTAssertEqual(rig.actions, [.recreateSession])
    }

    func testTheDegradedStateEndsWithTheFirstPicture() throws {
        let rig = try Rig()
        rig.workers[0].answers = false
        rig.newWorkersAnswer = false
        rig.feed(seconds: 5)
        XCTAssertEqual(rig.actions, [.recreateSession, .recreateSession, .signalDegraded])
        XCTAssertEqual(rig.recoveries, 0)

        rig.workers[2].deliver()
        rig.workers[2].deliver()
        XCTAssertEqual(rig.recoveries, 1)
    }

    func testShutdownDoesNotWaitForAStuckDecoder() throws {
        let rig = try Rig()
        rig.workers[0].answers = false
        rig.feed(seconds: 1)
        let started = DispatchTime.now().uptimeNanoseconds
        rig.decoder.shutdown()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - started, 5_000_000_000)
        rig.workers[0].deliver()
        XCTAssertEqual(rig.pictures, 0)
    }
}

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

    private final class Log {
        var workers: [FakeWorker] = []
        var nowNs: UInt64 = 1
        /// Whether decoders made from now on answer.
        var newWorkersAnswer = true
        var pictures = 0
        var failures = 0
        var recoveries = 0
        var actions: [DecodeRecoveryAction] = []

        deinit { for worker in workers { worker.release.signal() } }
    }

    private func makeDecoder(_ log: Log) throws -> RecoveringVideoDecoder {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &made)
        let picture = try XCTUnwrap(made)
        let decoder = RecoveringVideoDecoder(
            makeWorker: {
                let worker = FakeWorker(picture: picture)
                worker.answers = log.newWorkersAnswer
                log.workers.append(worker)
                return worker
            },
            nowNs: { log.nowNs })
        decoder.onDecodedFrame = { _ in log.pictures += 1 }
        decoder.onFrameDecodeFailed = { log.failures += 1 }
        decoder.onRecoveryAction = { log.actions.append($0) }
        decoder.onRecovered = { log.recoveries += 1 }
        return decoder
    }

    private func feed(_ decoder: RecoveringVideoDecoder, _ log: Log, seconds: Int) {
        for _ in 0..<(seconds * 50) {
            decoder.decode(data: Data([1]), isKeyframe: false)
            log.nowNs += 20_000_000
        }
    }

    private let parameters = CodecParameterSets.h264(sps: Data([1]), pps: Data([2]))

    func testASilentDecoderIsReplacedAndThePictureReturns() throws {
        let log = Log()
        let decoder = try makeDecoder(log)
        decoder.setParameterSets(parameters)
        feed(decoder, log, seconds: 1)
        XCTAssertEqual(log.pictures, 50)

        // One error, then nothing: how it was seen on a real Mac.
        log.workers[0].answers = false
        log.workers[0].onFrameDecodeFailed?()
        feed(decoder, log, seconds: 3)

        XCTAssertEqual(log.workers.count, 2)
        XCTAssertEqual(log.actions, [.recreateSession], "the client asks for a keyframe on this")
        XCTAssertEqual(log.workers[1].parameterSets, parameters)
        XCTAssertEqual(log.pictures, 50 + log.workers[1].frames)
        XCTAssertGreaterThan(log.workers[1].frames, 40)
        XCTAssertEqual(log.workers[0].shutdownStarted.wait(timeout: .now() + 5), .success)
    }

    func testAReplacedDecoderIsNotHeard() throws {
        let log = Log()
        let decoder = try makeDecoder(log)
        log.workers[0].answers = false
        log.newWorkersAnswer = false
        feed(decoder, log, seconds: 3)
        XCTAssertEqual(log.workers.count, 2)

        log.workers[0].deliver()
        log.workers[0].onFrameDecodeFailed?()
        log.workers[0].onRecoveryAction?(.surfaceError)
        XCTAssertEqual(log.pictures, 0)
        XCTAssertEqual(log.failures, 0)
        XCTAssertEqual(log.actions, [.recreateSession])
    }

    func testTheDegradedStateEndsWithTheFirstPicture() throws {
        let log = Log()
        let decoder = try makeDecoder(log)
        log.workers[0].answers = false
        log.newWorkersAnswer = false
        feed(decoder, log, seconds: 5)
        XCTAssertEqual(log.actions, [.recreateSession, .recreateSession, .signalDegraded])
        XCTAssertEqual(log.recoveries, 0)

        log.workers[2].deliver()
        log.workers[2].deliver()
        XCTAssertEqual(log.recoveries, 1)
    }

    /// VideoToolbox holds an unretained pointer to the decoder, so frames still
    /// in flight must be drained before it is freed.
    func testADroppedDecoderIsStillShutDown() throws {
        let log = Log()
        do {
            let decoder = try makeDecoder(log)
            decoder.decode(data: Data([1]), isKeyframe: true)
        }
        XCTAssertEqual(log.workers[0].shutdownStarted.wait(timeout: .now() + 5), .success)
    }

    func testShutdownDoesNotWaitForAStuckDecoder() throws {
        let log = Log()
        let decoder = try makeDecoder(log)
        log.workers[0].answers = false
        feed(decoder, log, seconds: 1)
        let started = DispatchTime.now().uptimeNanoseconds
        decoder.shutdown()
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - started, 5_000_000_000)
        log.workers[0].deliver()
        XCTAssertEqual(log.pictures, 0)
    }
}

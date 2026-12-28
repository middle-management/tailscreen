import Foundation
import TailscreenAudio
import TailscreenProtocol
import XCTest

@testable import TailscreenViewer

final class ViewerAudioReceiverTests: XCTestCase {
    private final class CountingSink: AudioSink {
        let played = Guarded(0)
        let onPlay: @Sendable () -> Void
        init(onPlay: @escaping @Sendable () -> Void = {}) { self.onPlay = onPlay }
        func play(_ pcm: [Float]) {
            played.withLock { $0 += 1 }
            onPlay()
        }
    }

    private final class NoVideo: VideoDecoding, VideoSink {
        var onDecodedFrame: ((any DecodedFrame) -> Void)?
        var onDecodeFailure: (() -> Void)?
        func decode(accessUnit: Data, codec: VideoCodec, isKeyframe: Bool) {}
        func present(_ frame: any DecodedFrame) {}
    }

    private func makeSession(sink: AudioSink?) -> ViewerSession {
        ViewerSession(
            caps: [], decoder: NoVideo(), videoSink: NoVideo(), audioSink: sink,
            onControlToSend: { _ in })
    }

    private func voice(_ count: Int, ssrc: UInt32 = RTPHeader.sharerVoiceSSRC) throws -> [Data] {
        let encoder = try OpusVoiceEncoder()
        let packetizer = AudioRTPPacketizer(ssrc: ssrc)
        let silence = [Float](repeating: 0, count: OpusVoiceEncoder.frameSamples)
        return try (0..<count).map { _ in
            packetizer.packetize(au: try XCTUnwrap(try encoder.encode(pcm: silence)))
        }
    }

    /// The main thread is held for the whole call, as drawing holds it.
    @MainActor
    func testVoicePlaysWhileTheMainThreadIsBusy() throws {
        let allPlayed = DispatchSemaphore(value: 0)
        let sink = CountingSink { allPlayed.signal() }
        let session = makeSession(sink: sink)
        let audio = session.audio
        let packets = try voice(5)
        Thread.detachNewThread {
            for (index, packet) in packets.enumerated() {
                _ = audio.take(packet, nowNs: UInt64(index + 1) * 20_000_000)
            }
        }
        for _ in packets { XCTAssertEqual(allPlayed.wait(timeout: .now() + 10), .success) }
        XCTAssertEqual(audio.lastArrivalNs, 100_000_000)
        XCTAssertEqual(session.diagnostics.audioPacketsReceived, 5)
    }

    func testLeavesEverythingButSoundToTheSession() throws {
        let audio = makeSession(sink: CountingSink()).audio
        var video = try voice(1)[0]
        video[video.startIndex + 1] = RTPHeader.h264PayloadType
        for packet in [
            video, ScreenShareControlMessage.encode(.serverBye), Data(), Data([0x80])
        ] {
            XCTAssertFalse(audio.take(packet, nowNs: 1))
        }
        XCTAssertEqual(audio.lastArrivalNs, 0)
    }

    func testSoundIsCountedWhenTheHostPlaysNone() throws {
        let session = makeSession(sink: nil)
        XCTAssertTrue(session.audio.take(try voice(1)[0], nowNs: 7))
        XCTAssertEqual(session.diagnostics.audioPacketsReceived, 1)
        XCTAssertEqual(session.audio.lastArrivalNs, 7)
    }

    func testTakesAndReadsFromSeveralThreads() throws {
        let sink = CountingSink()
        let audio = makeSession(sink: sink).audio
        let streams = try (0..<4).map { try voice(50, ssrc: 100 + UInt32($0)) }
        DispatchQueue.concurrentPerform(iterations: 5) { thread in
            if thread == 4 {
                for _ in 0..<500 { _ = (audio.packetCount, audio.lastArrivalNs) }
                return
            }
            for (index, packet) in streams[thread].enumerated() {
                XCTAssertTrue(audio.take(packet, nowNs: UInt64(index + 1) * 20_000_000))
            }
        }
        XCTAssertEqual(audio.packetCount, 200)
        XCTAssertGreaterThan(sink.played.withLock { $0 }, 0)
    }
}

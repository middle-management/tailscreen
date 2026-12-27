import TailscreenAudio
import XCTest

@testable import TailscreenViewer

final class PlayoutReserveTests: XCTestCase {
    private let ms: UInt64 = 1_000_000
    private let frame = 960

    func testSoundAfterASilenceWaitsForTheReserve() {
        var reserve = PlayoutReserve()
        reserve.resume(deviceHasRunDry: true, nowNs: 1_000 * ms)
        XCTAssertEqual(reserve.holdNs(queuedSamples: frame, nowNs: 1_000 * ms), 120 * ms)
        XCTAssertEqual(reserve.holdNs(queuedSamples: frame * 4, nowNs: 1_060 * ms), 60 * ms)
        XCTAssertNil(reserve.holdNs(queuedSamples: frame * 6, nowNs: 1_100 * ms))
        XCTAssertNil(
            reserve.holdNs(queuedSamples: frame, nowNs: 1_101 * ms), "once started, it keeps going")
    }

    func testASoundShorterThanTheReserveStillPlays() {
        var reserve = PlayoutReserve()
        reserve.resume(deviceHasRunDry: true, nowNs: 0)
        XCTAssertNotNil(reserve.holdNs(queuedSamples: frame, nowNs: 119 * ms))
        XCTAssertNil(reserve.holdNs(queuedSamples: frame, nowNs: 120 * ms))
    }

    func testSoundIsNotHeldWhileTheDeviceIsPlaying() {
        var reserve = PlayoutReserve()
        reserve.resume(deviceHasRunDry: false, nowNs: 0)
        XCTAssertNil(reserve.holdNs(queuedSamples: frame, nowNs: 0))
    }

    /// The bug itself: one of two voices mutes, and the other must not break up.
    func testAMuteDoesNotSilenceTheOtherVoice() {
        for seed in 1...10 as ClosedRange<UInt64> {
            for unevenMs in [0, 15] {
                XCTAssertEqual(
                    silentMs(seed: seed, unevenMs: unevenMs, holds: true), 0,
                    "seed \(seed), uneven by \(unevenMs) ms")
                XCTAssertGreaterThan(
                    silentMs(seed: seed, unevenMs: unevenMs, holds: false), 10,
                    "the model must show the gap")
            }
        }
    }

    /// The real mixer and reserve against a modelled device that starts at
    /// once and holds 100 ms, as WASAPI does. One voice talks for 20 s while
    /// the other mutes for two seconds of every four.
    private func silentMs(seed: UInt64, unevenMs: Int, holds: Bool) -> Int {
        var random = seed &* 7_919
        var arrivals: [(ms: Int, ssrc: UInt32)] = []
        for voice in 0..<2 {
            var last = 0
            for n in 0..<1_000 where voice == 0 || (n / 100) % 2 == 0 {
                random = random &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                last = max(last, n * 20 + voice * 7 + Int(random >> 33) % (unevenMs + 1))
                arrivals.append((last, UInt32(voice + 2)))
            }
        }
        arrivals.sort { ($0.ms, $0.ssrc) < ($1.ms, $1.ssrc) }

        var mixer = VoiceMixer()
        var reserve = PlayoutReserve()
        var next = 0
        var queued = 0
        var wasEmpty = true
        var deviceMs = 0
        var hasStarted = false
        var silent = 0
        for now in 0..<19_500 {
            let nowNs = UInt64(now + 1_000) * ms
            while next < arrivals.count, arrivals[next].ms <= now {
                queued += mixer.add(ssrc: arrivals[next].ssrc, samples: [0], nowNs: nowNs).count
                next += 1
            }
            while queued > 0, deviceMs <= 80 {
                if wasEmpty {
                    reserve.resume(deviceHasRunDry: holds && deviceMs == 0, nowNs: nowNs)
                    wasEmpty = false
                }
                if reserve.holdNs(queuedSamples: queued * frame, nowNs: nowNs) != nil { break }
                queued -= 1
                deviceMs += 20
                hasStarted = true
            }
            if queued == 0 { wasEmpty = true }
            if deviceMs > 0 { deviceMs -= 1 } else if hasStarted { silent += 1 }
        }
        return silent
    }
}

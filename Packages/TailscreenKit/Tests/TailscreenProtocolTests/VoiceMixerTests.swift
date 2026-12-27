import Foundation
import XCTest

@testable import TailscreenAudio

/// `VoiceMixer` — the sum between "one Opus decoder per SSRC" and "one
/// playback queue per host". A wrong pairing still delivers every frame, and
/// only sounds garbled, so these check how many frames come out and exactly
/// which of each voice's frames went into them.
final class VoiceMixerTests: XCTestCase {
    private func ms(_ value: Int) -> UInt64 { UInt64(value) * 1_000_000 }

    private func frame(_ value: Float, count: Int = 960) -> [Float] {
        [Float](repeating: value, count: count)
    }

    // MARK: - One voice

    func testASingleVoicePassesThroughUnheldAndUnchanged() {
        var mixer = VoiceMixer()
        for k in 0..<10 {
            let samples = (0..<960).map { Float(sin(Double(k * 960 + $0) * 0.05)) * 0.4 }
            let out = mixer.add(ssrc: 7, samples: samples, nowNs: ms(1000 + 20 * k))
            XCTAssertEqual(out, [samples], "frame \(k): a lone voice is never held or altered")
        }
        XCTAssertEqual(mixer.liveVoiceCount, 1)
    }

    /// A burst (a stall ending, or concealment) plays in order, whole.
    func testALoneVoicesBurstIsNotHeldOrSummed() {
        var mixer = VoiceMixer()
        for k in 1...12 {
            let value = Float(k) / 100
            XCTAssertEqual(mixer.add(ssrc: 2, samples: frame(value), nowNs: ms(1000)), [frame(value)])
        }
    }

    // MARK: - Summing

    func testTwoVoicesBecomeOneSummedFrame() {
        var mixer = VoiceMixer()
        XCTAssertEqual(mixer.add(ssrc: 2, samples: frame(0.25), nowNs: ms(1000)), [frame(0.25)])
        XCTAssertEqual(mixer.add(ssrc: 3, samples: frame(0.5), nowNs: ms(1005)), [], "waits for the other voice")
        XCTAssertEqual(mixer.liveVoiceCount, 2)
        XCTAssertEqual(
            mixer.add(ssrc: 2, samples: frame(0.125), nowNs: ms(1020)), [frame(0.625)],
            "leaves the moment both voices are in")
    }

    func testThreeVoicesSumOnce() {
        var mixer = VoiceMixer()
        _ = mixer.add(ssrc: 2, samples: frame(0.1), nowNs: ms(1000))
        XCTAssertEqual(mixer.add(ssrc: 3, samples: frame(0.2), nowNs: ms(1003)), [])
        XCTAssertEqual(mixer.add(ssrc: 4, samples: frame(0.3), nowNs: ms(1006)), [])
        let out = mixer.add(ssrc: 2, samples: frame(0.4), nowNs: ms(1020))
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out.first?.first ?? 0, 0.9, accuracy: 1e-6)
    }

    func testTheSumIsClampedToUnitRange() {
        for sign: Float in [1, -1] {
            var mixer = VoiceMixer()
            _ = mixer.add(ssrc: 2, samples: frame(0), nowNs: ms(1000))
            _ = mixer.add(ssrc: 3, samples: frame(0.7 * sign), nowNs: ms(1005))
            XCTAssertEqual(
                mixer.add(ssrc: 2, samples: frame(0.8 * sign), nowNs: ms(1020)), [frame(sign)])
        }
    }

    /// Opus can hand back a short frame; the rest is the longer voice alone.
    func testMismatchedFrameLengthsSumOverTheOverlap() {
        var mixer = VoiceMixer()
        _ = mixer.add(ssrc: 2, samples: frame(0), nowNs: ms(1000))
        _ = mixer.add(ssrc: 3, samples: frame(0.25, count: 480), nowNs: ms(1005))
        XCTAssertEqual(
            mixer.add(ssrc: 2, samples: frame(0.5), nowNs: ms(1020)),
            [frame(0.75, count: 480) + frame(0.5, count: 480)])
    }

    // MARK: - Uneven networks

    /// Numbered frames through a simulated network. Voice `v` writes its frame
    /// number at sample `v`, so each output frame says what it was made of
    /// (0: nothing from that voice).
    private func numberedRun(
        voices: Int, frames: Int, arrivalMs: (_ voice: Int, _ frame: Int) -> Double?
    ) -> [[Int]] {
        var arrivals: [(at: Double, voice: Int, frame: Int)] = []
        for voice in 0..<voices {
            var last = 0.0
            for number in 1...frames {
                guard let at = arrivalMs(voice, number) else { continue }
                last = max(last, at)  // one path never reorders its own packets
                arrivals.append((last, voice, number))
            }
        }
        arrivals.sort { ($0.at, $0.voice, $0.frame) < ($1.at, $1.voice, $1.frame) }

        var mixer = VoiceMixer()
        var output: [[Int]] = []
        for arrival in arrivals {
            var samples = [Float](repeating: 0, count: voices)
            samples[arrival.voice] = Float(arrival.frame) / 10_000
            let now = UInt64((1000 + arrival.at) * 1_000_000)
            for mixed in mixer.add(ssrc: UInt32(arrival.voice + 2), samples: samples, nowNs: now) {
                output.append(mixed.map { Int(($0 * 10_000).rounded()) })
            }
        }
        return output
    }

    /// How often a voice's frames did not follow each other, ignoring the
    /// first second, in which the voices find their places.
    private func breaks(_ output: [[Int]], voice: Int) -> Int {
        let numbers = output.dropFirst(50).map { $0[voice] }
        return zip(numbers, numbers.dropFirst()).filter { $1 != $0 + 1 }.count
    }

    /// The bug that garbled group calls: pairing by arrival time split one
    /// slot in two whenever delay varied, up to doubling the frame rate.
    func testUnevenDelayNeitherSplitsNorSkipsAnyVoice() {
        for voices in 2...4 {
            for spread in [0.0, 15, 40] {
                var random = SeededRandom(state: UInt64(voices))
                var delays: [[Double]] = []
                for _ in 0..<voices {
                    delays.append((0...1000).map { _ in Double.random(in: 0...max(spread, 0.001), using: &random) })
                }
                let output = numberedRun(voices: voices, frames: 1000) { voice, number in
                    Double(number * 20 + voice * 5) + delays[voice][number]
                }
                let context = "\(voices) voices, delay varying \(spread) ms"
                XCTAssertLessThanOrEqual(output.count, 1000 + 3, context)
                XCTAssertGreaterThan(output.count, 990, context)
                for voice in 0..<voices {
                    XCTAssertEqual(breaks(output, voice: voice), 0, "\(context), voice \(voice)")
                }
            }
        }
    }

    /// Someone else's bad network must not reach this voice, and their backlog
    /// must not be played as extra frames between this one's.
    func testAStalledVoiceDoesNotDamageTheOther() {
        for stallMs in [150, 400] {
            // 950: the run ends between stalls, with both voices sending.
            let output = numberedRun(voices: 2, frames: 950) { voice, number in
                let at = number * 20
                let phase = at % 2000
                let isStalled = voice == 1 && at >= 2000 && phase < stallMs
                return Double(at + voice * 7 + (isStalled ? stallMs - phase : 0))
            }
            XCTAssertEqual(breaks(output, voice: 0), 0, "stall of \(stallMs) ms")
            XCTAssertLessThanOrEqual(output.count, 950 + 3)
            let lag = output.filter { $0[0] != 0 && $0[1] != 0 }.map { $0[0] - $0[1] }.max() ?? .max
            XCTAssertLessThanOrEqual(lag, 6, "within 120 ms: the stalled voice catches up afterwards")
        }
    }

    func testAVoiceThatMutesAndReturnsDoesNotDamageTheOther() {
        let output = numberedRun(voices: 2, frames: 1000) { voice, number in
            voice == 1 && (number / 50) % 2 == 1 ? nil : Double(number * 20 + voice * 7)
        }
        XCTAssertEqual(breaks(output, voice: 0), 0)
        XCTAssertGreaterThan(output.filter { $0[1] != 0 }.count, 450, "and is itself heard on return")
    }

    // MARK: - Leaving

    /// The wait for a voice that stopped happens once, is short, and loses
    /// nothing.
    func testAMutedVoiceIsWaitedForOnlyOnce() {
        var mixer = VoiceMixer()
        _ = mixer.add(ssrc: 2, samples: frame(0.01), nowNs: ms(1000))
        _ = mixer.add(ssrc: 3, samples: frame(0.1), nowNs: ms(1005))
        _ = mixer.add(ssrc: 2, samples: frame(0.02), nowNs: ms(1020))

        for k in 0..<3 {
            XCTAssertEqual(mixer.add(ssrc: 2, samples: frame(Float(k + 3) / 100), nowNs: ms(1040 + 20 * k)), [])
        }
        let released = mixer.add(ssrc: 2, samples: frame(0.06), nowNs: ms(1100))
        XCTAssertEqual(released, [frame(0.03), frame(0.04), frame(0.05), frame(0.06)])
        for k in 0..<50 {
            XCTAssertEqual(
                mixer.add(ssrc: 2, samples: frame(0.5), nowNs: ms(1120 + 20 * k)).count, 1,
                "never held again")
        }
        XCTAssertEqual(mixer.liveVoiceCount, 1, "and forgotten")
    }

    /// Frames missed long ago are not a debt: taking them out of new speech
    /// would silence a voice that has just come back.
    func testAReturningVoiceLosesNothingWhenTheOtherStops() {
        var mixer = VoiceMixer()
        for k in 0..<20 {
            _ = mixer.add(ssrc: 2, samples: frame(0.1), nowNs: ms(1000 + 20 * k))
            if k == 0 { _ = mixer.add(ssrc: 3, samples: frame(0.2), nowNs: ms(1005)) }
        }
        var heard = 0
        for k in 20..<70 {
            heard += mixer.add(ssrc: 3, samples: frame(0.2), nowNs: ms(1005 + 20 * k)).count
        }
        XCTAssertGreaterThanOrEqual(heard, 49)
    }

    func testResetForgetsTheVoicesAndDropsWhatWasHeld() {
        var mixer = VoiceMixer()
        _ = mixer.add(ssrc: 2, samples: frame(0.1), nowNs: ms(1000))
        _ = mixer.add(ssrc: 3, samples: frame(0.2), nowNs: ms(1005))
        XCTAssertEqual(mixer.liveVoiceCount, 2)
        mixer.reset()
        XCTAssertEqual(mixer.liveVoiceCount, 0)
        XCTAssertEqual(mixer.add(ssrc: 9, samples: frame(0.4), nowNs: ms(1010)), [frame(0.4)])
    }
}

/// The same "network" on every run and platform.
private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

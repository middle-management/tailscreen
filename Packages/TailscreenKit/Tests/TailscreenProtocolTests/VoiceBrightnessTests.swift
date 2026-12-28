import Foundation
import TailscreenAudio
import TailscreenProtocol
import XCTest

/// The reading behind a "you sound under water" report.
final class VoiceBrightnessTests: XCTestCase {
    private let frameSamples = OpusVoiceEncoder.frameSamples

    /// Voice-like: a 140 Hz buzz whose overtones fade upwards, cut off at
    /// `ceilingHz`.
    private func voice(frames: Int, ceilingHz: Double, gain: Double = 1) -> [[Float]] {
        let overtones = (1...Int(ceilingHz / 140)).map { 140.0 * Double($0) }
        return (0..<frames).map { frame in
            (0..<frameSamples).map { index in
                let t = Double(frame * frameSamples + index) / 48_000
                let sum = overtones.reduce(0.0) {
                    $0 + sin(2 * .pi * $1 * t + $1 * $1) / pow(1 + $1 / 700, 1.4)
                }
                return Float(0.05 * gain * sum)
            }
        }
    }

    private func reading(_ frames: [[Float]]) -> VoiceBrightness.Reading? {
        var brightness = VoiceBrightness()
        for frame in frames { brightness.add(frame) }
        return brightness.take()
    }

    func testAMuffledVoiceReadsFarBelowAClearOne() throws {
        let clear = try XCTUnwrap(reading(voice(frames: 50, ceilingHz: 12_000)))
        let muffled = try XCTUnwrap(reading(voice(frames: 50, ceilingHz: 1_500)))
        XCTAssertGreaterThan(clear.trebleDb, -15)
        XCTAssertLessThan(muffled.trebleDb, clear.trebleDb - 10)
        XCTAssertEqual(clear.voiceMs, 1_000)
    }

    /// Dull and faint are different faults.
    func testLoudnessDoesNotChangeTheBrightness() throws {
        let normal = try XCTUnwrap(reading(voice(frames: 20, ceilingHz: 12_000)))
        let faint = try XCTUnwrap(reading(voice(frames: 20, ceilingHz: 12_000, gain: 0.25)))
        XCTAssertEqual(normal.trebleDb, faint.trebleDb, accuracy: 0.1)
        XCTAssertEqual(normal.levelDb - faint.levelDb, 12, accuracy: 0.1)
    }

    /// The two ends of a call can only be compared if our codec leaves it alone.
    func testTheCodecDoesNotChangeTheReading() throws {
        let sent = voice(frames: 50, ceilingHz: 12_000)
        let encoder = try OpusVoiceEncoder()
        let decoder = try OpusVoiceDecoder()
        let received = try sent.map { try decoder.decode(au: XCTUnwrap(encoder.encode(pcm: $0))) }
        let before = try XCTUnwrap(reading(sent))
        let after = try XCTUnwrap(reading(received))
        XCTAssertEqual(before.trebleDb, after.trebleDb, accuracy: 1.5)
    }

    func testSilenceBetweenWordsIsLeftOut() throws {
        let words = voice(frames: 10, ceilingHz: 12_000)
        let hiss = (0..<40).map { _ in
            (0..<frameSamples).map { _ in Float.random(in: -0.004...0.004) }
        }
        XCTAssertNil(reading(hiss))
        XCTAssertEqual(reading(words + hiss), reading(words))
    }

    func testEachWindowStartsAfresh() {
        var brightness = VoiceBrightness()
        for frame in voice(frames: 5, ceilingHz: 12_000) { brightness.add(frame) }
        XCTAssertNotNil(brightness.take())
        XCTAssertNil(brightness.take())
    }

    /// What the split is for: a voice that is only dull while the other side is
    /// heard was dulled by echo cancellation.
    func testAVoiceOverPlaybackIsKeptApart() throws {
        let clear = voice(frames: 10, ceilingHz: 12_000)
        let muffled = voice(frames: 10, ceilingHz: 1_500)
        var uplink = UplinkBrightness()
        var now: UInt64 = 1_000_000_000
        for frame in clear {
            uplink.add(frame, nowNs: now)
            now += 20_000_000
        }
        for frame in muffled {
            uplink.notePlayback(clear[0], nowNs: now)
            uplink.add(frame, nowNs: now)
            now += 20_000_000
        }
        // The far end stopped talking; its last words may still be playing.
        uplink.add(muffled[0], nowNs: now + 300_000_000)
        uplink.add(clear[0], nowNs: now + 500_000_000)

        let fields = uplink.takeFields()
        XCTAssertEqual(fields["voice_ms"], .int(220))
        XCTAssertEqual(fields["voice_ms_over_playback"], .int(220))
        XCTAssertGreaterThan(try decibels(fields["treble_db"]), -15)
        XCTAssertLessThan(try decibels(fields["treble_db_over_playback"]), -20)
        XCTAssertTrue(uplink.takeFields().isEmpty)
    }

    func testSilentPlaybackDoesNotCount() {
        var uplink = UplinkBrightness()
        uplink.notePlayback([Float](repeating: 0, count: frameSamples), nowNs: 1_000_000_000)
        uplink.add(voice(frames: 1, ceilingHz: 12_000)[0], nowNs: 1_000_000_000)
        let fields = uplink.takeFields()
        XCTAssertEqual(fields["voice_ms"], .int(20))
        XCTAssertNil(fields["voice_ms_over_playback"])
    }

    func testTheRowsCarryIt() throws {
        var uplink = UplinkBrightness()
        let frame = voice(frames: 1, ceilingHz: 12_000)[0]
        uplink.add(frame, nowNs: 0)
        let sent = UplinkStats().uplinkSummaryFields(
            since: UplinkStats(), windowNs: 5_000_000_000,
            context: .init(capturing: true, captureLumpMs: 100, brightness: uplink))
        XCTAssertEqual(sent["capture_lump_ms"], .double(100))
        let heard = VoiceStats().audioSummaryFields(
            since: VoiceStats(), windowNs: 5_000_000_000,
            context: .init(voiceStreams: 1, brightness: reading([frame])))
        for key in ["voice_ms", "treble_db", "voice_db"] {
            XCTAssertNotNil(sent[key])
            XCTAssertEqual(sent[key], heard[key])
        }
    }

    private func decibels(_ value: DiagnosticValue?) throws -> Double {
        guard case .double(let decibels) = value else {
            return try XCTUnwrap(nil, "no reading")
        }
        return decibels
    }
}

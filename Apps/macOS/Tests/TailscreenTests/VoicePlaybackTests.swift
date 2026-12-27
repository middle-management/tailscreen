import AVFoundation
import XCTest

@testable import Tailscreen

/// `VoicePlayback` through a real `AVAudioEngine`, rendered offline so it needs
/// no audio device. A 440 Hz tone goes in; any gap, repeat or lost frame shows.
///
/// These run on the main thread and never give it back, which is the point: a
/// busy interface must not reach the sound.
final class VoicePlaybackTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private static let frame = 960
    private let engine = AVAudioEngine()
    private let overruns = Counter()
    private let underruns = Counter()
    /// First used once `setUpWithError` has given the engine its format.
    private lazy var playback = VoicePlayback(
        label: "test", format: engine.manualRenderingFormat, targetDepth: { 3 },
        onOverrun: { [overruns] in overruns.bump() },
        onUnderrun: { [underruns] in underruns.bump() })
    private var sentFrames = 0

    override func setUpWithError() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        try engine.enableManualRenderingMode(
            .offline, format: format, maximumFrameCount: AVAudioFrameCount(Self.frame))
        engine.attach(playback.node)
        engine.connect(playback.node, to: engine.mainMixerNode, format: format)
        try engine.start()
        playback.resume()
    }

    override func tearDown() {
        playback.suspend()
        engine.stop()
    }

    private func sendTone() {
        let start = sentFrames * Self.frame
        playback.enqueue(
            (0..<Self.frame).map { Float(0.3 * sin(2 * Double.pi * 440 * Double(start + $0) / 48_000)) })
        sentFrames += 1
        playback.flushForTesting()
    }

    private func render() throws -> [Float] {
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(Self.frame)))
        let status = try engine.renderOffline(AVAudioFrameCount(Self.frame), to: buffer)
        XCTAssertEqual(status, .success)
        Thread.sleep(forTimeInterval: 0.005)  // AVFAudio reports consumed buffers on its own queue
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        return Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
    }

    private func playTone(frames: Int) throws -> [Float] {
        var output: [Float] = []
        for _ in 0..<frames {
            sendTone()
            output += try render()
        }
        return output
    }

    /// A pure sine satisfies x[n+1] = 2cos(w)x[n] - x[n-1]; a break does not.
    private func assertUnbrokenTone(_ output: [Float], line: UInt = #line) throws {
        let start = try XCTUnwrap(output.firstIndex { abs($0) > 0.05 }, "silent", line: line)
        let tone = output[start...].dropFirst(Self.frame).map(Double.init)
        XCTAssertGreaterThan(tone.count, 20 * Self.frame, line: line)
        let k: Double = 2 * cos(2 * Double.pi * 440 / 48_000)
        let breaks = tone.indices.dropFirst().dropLast().filter {
            abs(tone[$0 + 1] - k * tone[$0] + tone[$0 - 1]) > 0.005
        }
        XCTAssertEqual(breaks.count, 0, "first break at sample \(breaks.first ?? 0)", line: line)
        XCTAssertGreaterThan(tone.map(abs).max() ?? 0, 0.1, line: line)
    }

    func testAToneIsUnbrokenWhileTheMainThreadIsBusy() throws {
        XCTAssertTrue(Thread.isMainThread)
        try assertUnbrokenTone(try playTone(frames: 50))
        XCTAssertEqual(overruns.count, 0)
        XCTAssertEqual(underruns.count, 0)
    }

    /// A count that survives an engine stop drops every later arrival.
    func testSoundReturnsAfterASuspendWithAFullQueue() throws {
        for _ in 0..<8 { sendTone() }
        XCTAssertEqual(overruns.count, 2, "the cap is the target plus slack")
        XCTAssertEqual(playback.suspend(), 6)
        sendTone()  // arrives while the engine is down

        playback.resume()
        try assertUnbrokenTone(try playTone(frames: 50))
        XCTAssertEqual(overruns.count, 2)
    }
}

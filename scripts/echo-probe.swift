// Temporary: does a capture helper's `excludesCurrentProcessAudio` also leave
// out the sound of the app that started it? One binary, as in Tailscreen: the
// app plays 1 kHz and starts itself again to capture.
import AVFoundation
import AppKit
import ScreenCaptureKit

func say(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

final class Tone {
    private let engine = AVAudioEngine()
    init() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let node = AVAudioSourceNode(format: format, renderBlock: Tone.render())
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        try engine.start()
    }
    private static func render() -> AVAudioSourceNodeRenderBlock {
        var phase = 0.0
        return { _, _, count, list in
            for buffer in UnsafeMutableAudioBufferListPointer(list) {
                let out = buffer.mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<Int(count) {
                    out[i] = Float(0.3 * sin(phase))
                    phase += 2 * .pi * 1_000 / 48_000
                }
            }
            return noErr
        }
    }
}

final class Meter: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var squares = 0.0
    private var samples = 0
    func stream(
        _ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType
    ) {
        guard type == .audio else { return }
        try? buffer.withAudioBufferList { list, _ in
            lock.lock()
            defer { lock.unlock() }
            for part in list {
                let data = UnsafeRawBufferPointer(start: part.mData, count: Int(part.mDataByteSize))
                for sample in data.bindMemory(to: Float.self) {
                    squares += Double(sample) * Double(sample)
                    samples += 1
                }
            }
        }
    }
    var result: String {
        lock.lock()
        defer { lock.unlock() }
        guard samples > 0 else { return "NO AUDIO DELIVERED" }
        let db = 10 * log10(max(squares / Double(samples), 1e-12))
        return String(format: "%.1f dB over %d samples: %@", db, samples, db > -60 ? "HEARD" : "silent")
    }
}

func capture(exclude: Bool, withoutApp: Bool, label: String) async throws {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    let display = content.displays[0]
    let mine = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
    let filter =
        withoutApp
        ? SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])
        : SCContentFilter(display: display, excludingWindows: [])
    let config = SCStreamConfiguration()
    config.width = 320
    config.height = 200
    config.capturesAudio = true
    config.sampleRate = 48_000
    config.channelCount = 1
    config.excludesCurrentProcessAudio = exclude
    let meter = Meter()
    let stream = SCStream(filter: filter, configuration: config, delegate: nil)
    let queue = DispatchQueue(label: "meter")
    try stream.addStreamOutput(meter, type: .audio, sampleHandlerQueue: queue)
    try stream.addStreamOutput(meter, type: .screen, sampleHandlerQueue: queue)
    try await stream.startCapture()
    try await Task.sleep(for: .seconds(4))
    try await stream.stopCapture()
    say("RESULT \(label): \(meter.result) (apps matched: \(mine.count))")
}

@main struct Probe {
    static func main() async throws {
        let args = CommandLine.arguments
        if args.count > 1 {
            try await capture(
                exclude: args.contains("exclude"), withoutApp: args.contains("without-app"),
                label: args.last!)
            return
        }
        say("bundle \(Bundle.main.bundleIdentifier ?? "none")")
        // As the real app is: known to the window server, not a bare tool.
        await MainActor.run { _ = NSApplication.shared.setActivationPolicy(.accessory) }
        let tone = try Tone()
        try await Task.sleep(for: .seconds(1))
        for mode in [
            ["helper", "helper, nothing left out (must be heard)"],
            ["helper", "exclude", "helper, own sound left out (what we ship)"],
            ["helper", "helper, nothing left out, again (must be heard)"],
        ] {
            let helper = Process()
            helper.executableURL = Bundle.main.executableURL
            helper.arguments = mode
            try helper.run()
            helper.waitUntilExit()
            if helper.terminationStatus != 0 { say("helper failed: \(mode)") }
            // The capture service refuses a new stream right after the last.
            try await Task.sleep(for: .seconds(3))
        }
        try await capture(exclude: true, withoutApp: false, label: "same process, own sound left out (must be silent)")
        try await Task.sleep(for: .seconds(3))
        try await capture(exclude: false, withoutApp: false, label: "same process, nothing left out (must be heard)")
        withExtendedLifetime(tone) {}
    }
}

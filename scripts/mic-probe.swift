// Temporary: how much sound does the microphone hand over at a time through a
// tap, and through a sink node, with echo cancellation on as in a call?
import AVFoundation

func say(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0, frames = 0, longest = 0, buffers = 0, perBuffer = 0
    private var peak: Float = 0
    private var firstNs: UInt64 = 0, lastNs: UInt64 = 0, firstFrames = 0
    func note(_ list: UnsafePointer<AudioBufferList>, _ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        lastNs = DispatchTime.now().uptimeNanoseconds
        if calls == 0 { firstNs = lastNs; firstFrames = count }
        calls += 1
        frames += count
        longest = max(longest, count)
        let all = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        buffers = all.count
        perBuffer = Int(all[0].mNumberChannels)
        if let data = all[0].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<count { peak = max(peak, abs(data[i * perBuffer])) }
        }
    }
    func report(_ label: String, _ format: AVAudioFormat) {
        lock.lock()
        defer { lock.unlock() }
        let seconds = Double(lastNs - firstNs) / 1e9
        let rate = seconds > 0 ? Double(frames - firstFrames) / seconds : 0
        let lump = Double(longest) * 1000 / format.sampleRate
        say(
            "RESULT \(label): calls=\(calls) longest=\(longest) (\(String(format: "%.1f", lump)) ms) "
                + "claimed=\(format.sampleRate) Hz x\(format.channelCount) measured=\(Int(rate)) Hz "
                + "buffers=\(buffers) channelsPerBuffer=\(perBuffer) peak=\(peak)")
    }
}

func tapBlock(_ counter: Counter) -> AVAudioNodeTapBlock {
    { buffer, _ in counter.note(buffer.audioBufferList, Int(buffer.frameLength)) }
}
func sinkBlock(_ counter: Counter) -> AVAudioSinkNodeReceiverBlock {
    { _, count, list in
        counter.note(list, Int(count))
        return noErr
    }
}

func measure(sink useSink: Bool, voiceProcessing: Bool, startedFirst: Bool) async throws {
    let engine = AVAudioEngine()
    let counter = Counter()
    let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let player = AVAudioPlayerNode()
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: mono)
    // The app is already playing voices when the microphone comes on.
    if startedFirst {
        try engine.start()
        try await Task.sleep(for: .milliseconds(500))
        engine.stop()
    }
    if voiceProcessing {
        try engine.inputNode.setVoiceProcessingEnabled(true)
        try engine.outputNode.setVoiceProcessingEnabled(true)
        engine.connect(player, to: engine.mainMixerNode, format: mono)
    }
    let label = "\(useSink ? "sink" : "tap") voiceProcessing=\(voiceProcessing) startedFirst=\(startedFirst)"
    say("\(label): before start \(engine.inputNode.outputFormat(forBus: 0))")
    let sink = AVAudioSinkNode(receiverBlock: sinkBlock(counter))
    if useSink {
        engine.attach(sink)
        engine.connect(engine.inputNode, to: sink, format: nil)
    } else {
        let quiet = AVAudioMixerNode()
        engine.attach(quiet)
        quiet.outputVolume = 0
        engine.connect(engine.inputNode, to: quiet, format: nil)
        engine.connect(quiet, to: engine.mainMixerNode, format: mono)
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil, block: tapBlock(counter))
    }
    try engine.start()
    try await Task.sleep(for: .seconds(4))
    counter.report(label, useSink ? sink.inputFormat(forBus: 0) : engine.inputNode.outputFormat(forBus: 0))
    engine.stop()
}

@main struct Probe {
    static func main() async throws {
        say("microphone access: \(await AVCaptureDevice.requestAccess(for: .audio))")
        for processing in [true, false] {
            for sink in [false, true] {
                for first in [true, false] {
                    do { try await measure(sink: sink, voiceProcessing: processing, startedFirst: first) } catch {
                        say("RESULT sink=\(sink) voiceProcessing=\(processing) startedFirst=\(first): \(error)")
                    }
                }
            }
        }
    }
}

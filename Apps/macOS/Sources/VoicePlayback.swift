import AVFoundation
import Foundation
import TailscreenAudio

/// One `AVAudioPlayerNode` and the bookkeeping for its queue, on a serial
/// queue of its own. **Never the main actor:** decoded audio waiting behind a
/// busy interface runs dry, then arrives in a lump that overflows the cap, and
/// the jitter target cannot adapt because it is measured upstream of here.
///
/// The owner attaches and connects `node`, and brackets every engine stop with
/// `suspend()` / `resume()`.
///
/// `@unchecked Sendable`: `accounting` and `isReady` are touched only on
/// `queue`; the rest is immutable, and `AVAudioPlayerNode` scheduling is
/// thread-safe.
final class VoicePlayback: @unchecked Sendable {
    let node = AVAudioPlayerNode()
    /// 48 kHz mono Float32, the codec's format.
    let format: AVAudioFormat

    private let queue: DispatchQueue
    private let targetDepth: @Sendable () -> Int
    private let onOverrun: @Sendable () -> Void
    private let onUnderrun: @Sendable () -> Void
    /// AVAudioPlayerNode exposes no queue depth of its own.
    private var accounting = PlaybackQueueAccounting()
    private var isReady = false

    init(
        label: String,
        format: AVAudioFormat,
        targetDepth: @escaping @Sendable () -> Int,
        onOverrun: @escaping @Sendable () -> Void,
        onUnderrun: @escaping @Sendable () -> Void
    ) {
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
        self.format = format
        self.targetDepth = targetDepth
        self.onOverrun = onOverrun
        self.onUnderrun = onUnderrun
    }

    /// From any thread. Dropped while suspended.
    func enqueue(_ samples: [Float]) {
        queue.async { self.schedule(samples) }
    }

    /// The engine is running: the next arrivals prime and start the node.
    func resume() {
        queue.sync { isReady = true }
    }

    /// Empty the node and its bookkeeping, and hold it until `resume()`.
    /// Returns how many queued buffers were discarded.
    ///
    /// Call at every point the engine stops, before stopping it: a stop can
    /// discard buffers without completing them, and a count left pinned at the
    /// cap drops every later arrival. The accounting resets *before* the node
    /// stops, because `stop()` completes what it discards, and those
    /// completions must be orphans of the old generation.
    @discardableResult
    func suspend() -> Int {
        queue.sync {
            isReady = false
            let discarded = accounting.reset()
            node.stop()
            return discarded
        }
    }

    private func schedule(_ samples: [Float]) {
        guard isReady, let buffer = makeBuffer(samples) else { return }
        // Counts only if audio resumes shortly after; a drain followed by
        // silence was a mute or the end of the stream.
        if accounting.takeStarveVerdict(nowNs: DispatchTime.now().uptimeNanoseconds) {
            onUnderrun()
        }
        // The cap bounds latency when the sender's clock runs a hair fast.
        let verdict = accounting.schedule(
            targetDepth: targetDepth(), slack: VoiceChannel.playbackSlackBuffers,
            playerIsPlaying: node.isPlaying)
        guard case .schedule(let kickPlayback) = verdict else {
            onOverrun()
            return
        }
        let generation = accounting.generation
        // AVFAudio calls this on its own queue, sometimes from inside `stop()`.
        let onConsumed: @Sendable () -> Void = { [weak self] in
            self?.noteConsumed(generation: generation)
        }
        node.scheduleBuffer(buffer, completionHandler: onConsumed)
        // `play()` raises if the engine has stopped itself for a route change
        // that the owner has not handled yet; the next arrival retries.
        if kickPlayback, node.engine?.isRunning == true { node.play() }
    }

    private func noteConsumed(generation: Int) {
        queue.async {
            self.accounting.consumed(
                generation: generation, playerIsPlaying: self.node.isPlaying,
                nowNs: DispatchTime.now().uptimeNanoseconds)
        }
    }

    private func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let destination = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() { destination[index] = sample }
        return buffer
    }

    #if DEBUG
    func flushForTesting() { queue.sync {} }
    #endif
}

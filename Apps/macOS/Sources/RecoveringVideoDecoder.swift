import CoreVideo
import Foundation
import TailscaleKit
import TailscreenProtocol
import TailscreenViewer

/// What `RecoveringVideoDecoder` needs of a decoder. Every submitted frame
/// must end in `onDecodedFrame` or `onFrameDecodeFailed`.
protocol VideoDecodeWorker: AnyObject, Sendable {
    var onDecodedFrame: ((CVPixelBuffer) -> Void)? { get set }
    var onDecodeFailure: ((VideoCodec) -> Void)? { get set }
    var onFrameDecodeFailed: (() -> Void)? { get set }
    var onRecoveryAction: ((DecodeRecoveryAction) -> Void)? { get set }
    func setParameterSets(_ params: CodecParameterSets)
    func decode(data: Data, isKeyframe: Bool)
    /// May block for as long as the decoder is stuck.
    func shutdown()
}

extension VideoDecoder: VideoDecodeWorker {}

/// A `VideoDecoder` that is replaced when it goes silent (`DecodeStallWatch`).
///
/// Replaced whole, queue included: VideoToolbox calls on a stuck session can
/// block, so nothing here waits on one without a limit. The old decoder is
/// shut down on a background thread that keeps it alive, since VideoToolbox
/// holds an unretained pointer to it.
///
/// `@unchecked Sendable`: `setParameterSets`, `decode` and `shutdown` come from
/// one caller at a time; what the decoder's own threads touch is in `state`.
final class RecoveringVideoDecoder: @unchecked Sendable {
    var onDecodedFrame: ((CVPixelBuffer) -> Void)?
    var onDecodeFailure: ((VideoCodec) -> Void)?
    var onFrameDecodeFailed: (() -> Void)?
    var onRecoveryAction: ((DecodeRecoveryAction) -> Void)?
    /// The first picture after `.signalDegraded`.
    var onRecovered: (() -> Void)?

    private struct State {
        var watch = DecodeStallWatch()
        /// Callbacks from any other generation come from a discarded decoder.
        var generation = 0
        var isDegraded = false
    }
    private let state = Guarded(State())
    private let makeWorker: () -> any VideoDecodeWorker
    private let nowNs: () -> UInt64
    private var worker: any VideoDecodeWorker
    private var parameterSets: CodecParameterSets?
    private let logger = TSLogger()

    init(
        makeWorker: @escaping () -> any VideoDecodeWorker = { VideoDecoder() },
        nowNs: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.makeWorker = makeWorker
        self.nowNs = nowNs
        worker = makeWorker()
        wire(worker, generation: 0)
    }

    /// Dropped with frames still in flight, VideoToolbox would call back into a
    /// freed decoder. Harmless after `shutdown`.
    deinit {
        Self.discard(worker) {}
    }

    func setParameterSets(_ params: CodecParameterSets) {
        parameterSets = params
        worker.setParameterSets(params)
    }

    func decode(data: Data, isKeyframe: Bool) {
        let now = nowNs()
        let actions = state.withLock { $0.watch.submitting(nowNs: now) }
        if !actions.isEmpty {
            logger.log("RecoveringVideoDecoder: frames go in and nothing comes out, replacing the decoder")
            replaceWorker()
            for action in actions { report(action) }
        }
        worker.decode(data: data, isKeyframe: isKeyframe)
    }

    /// No callback starts after this returns.
    func shutdown() {
        state.withLock { $0.generation += 1 }
        let done = DispatchSemaphore(value: 0)
        Self.discard(worker) { done.signal() }
        if done.wait(timeout: .now() + 1) == .timedOut {
            logger.log("RecoveringVideoDecoder: the decoder did not stop within 1 s, leaving it behind")
        }
    }

    private func replaceWorker() {
        let generation = state.withLock { state -> Int in
            state.generation += 1
            return state.generation
        }
        Self.discard(worker) {}
        worker = makeWorker()
        wire(worker, generation: generation)
        if let parameterSets { worker.setParameterSets(parameterSets) }
    }

    private static func discard(_ worker: any VideoDecodeWorker, then done: @escaping @Sendable () -> Void) {
        // A thread of its own: a stuck one must not use up a shared pool.
        Thread.detachNewThread {
            worker.shutdown()
            done()
        }
    }

    private func report(_ action: DecodeRecoveryAction) {
        if action == .signalDegraded { state.withLock { $0.isDegraded = true } }
        onRecoveryAction?(action)
    }

    private func wire(_ worker: any VideoDecodeWorker, generation: Int) {
        worker.onDecodedFrame = { [weak self] buffer in
            guard let self else { return }
            let (isCurrent, recovered) = self.state.withLock { state -> (Bool, Bool) in
                guard state.generation == generation else { return (false, false) }
                state.watch.notePicture()
                defer { state.isDegraded = false }
                return (true, state.isDegraded)
            }
            guard isCurrent else { return }
            self.onDecodedFrame?(buffer)
            if recovered { self.onRecovered?() }
        }
        worker.onFrameDecodeFailed = { [weak self] in
            guard let self else { return }
            let isCurrent = self.state.withLock { state -> Bool in
                guard state.generation == generation else { return false }
                state.watch.noteFailure()
                return true
            }
            if isCurrent { self.onFrameDecodeFailed?() }
        }
        worker.onDecodeFailure = { [weak self] codec in
            guard let self, self.isCurrent(generation) else { return }
            self.onDecodeFailure?(codec)
        }
        worker.onRecoveryAction = { [weak self] action in
            guard let self, self.isCurrent(generation) else { return }
            self.report(action)
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        state.withLock { $0.generation == generation }
    }
}

// MARK: - Logger

private struct TSLogger: LogSink {
    var logFileHandle: Int32?

    func log(_ message: String) {
        print("[VideoDecoder] \(message)")
    }
}

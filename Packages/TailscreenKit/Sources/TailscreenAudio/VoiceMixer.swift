import Foundation

/// Sums several voices into the one frame per 20 ms that a host's single
/// playback queue can play. Queued separately they would play in turns.
///
/// Each voice keeps its own frames in order and gives one to every slot, so
/// frames pair by position in the stream. **Never pair them by arrival time**:
/// on an uneven network one slot's frames land further apart than a slot, and
/// every mismatch emits an extra frame that the queue must play or drop.
///
/// Arrival-driven, no timer. A slot leaves as soon as every live voice has
/// given it a frame, so a lone voice is never held. A late voice is waited for
/// at most `maxWaitNs`; the slot then leaves without it, and it is not waited
/// for again until it next sends, so a voice that mutes costs the others one
/// short wait.
///
/// A value type with no clock and no lock: the caller threads `nowNs` through
/// and confines the value itself (macOS `VoiceChannel` on its queue,
/// `VoiceDownlink` under its lock).
public struct VoiceMixer: Sendable {
    /// How long after its last frame a voice still counts as live.
    public static let liveWindowNs: UInt64 = 200_000_000

    /// Longest a slot waits for a late voice. A wait pauses everyone, so the
    /// playback queue has to be able to ride it out. A time and not a number of
    /// frames, because uneven delivery bunches frames when nobody is late.
    static let maxWaitNs: UInt64 = 60_000_000

    /// Frames a voice may have queued while a slot waits for another. More is
    /// the backlog of a stall: the slots it was meant for have left without it,
    /// and playing it would insert slots the other voices have nothing for.
    static let maxQueuedFrames = 5

    private struct Voice {
        var lastArrivalNs: UInt64 = 0
        var queued: [[Float]] = []
        /// A slot left without it and it has not sent since.
        var isLate = false
    }

    /// When the next slot started waiting; nil while nothing is queued.
    private var waitingSinceNs: UInt64?
    private var voices: [UInt32: Voice] = [:]

    public init() {}

    /// Number of voices heard within `liveWindowNs` of the last `add`. Test
    /// visibility.
    public var liveVoiceCount: Int { voices.count }

    /// Feed one decoded (or concealed) frame of one voice. Returns the frames
    /// that are ready to play, in playout order.
    ///
    /// - Parameter nowNs: the frame's arrival on the caller's monotonic clock.
    public mutating func add(ssrc: UInt32, samples: [Float], nowNs: UInt64) -> [[Float]] {
        // A stamp ahead of `nowNs` (clock skew) wraps, and is forgotten too.
        voices = voices.filter {
            !$0.value.queued.isEmpty || nowNs &- $0.value.lastArrivalNs <= Self.liveWindowNs
        }
        var voice = voices[ssrc] ?? Voice()
        voice.lastArrivalNs = nowNs
        voice.isLate = false
        voice.queued.append(samples)
        voices[ssrc] = voice

        var out: [[Float]] = []
        while isSlotReady(nowNs: nowNs) {
            out.append(takeSlot())
            waitingSinceNs = nil
        }
        if let queued = voices[ssrc]?.queued, !queued.isEmpty {
            waitingSinceNs = waitingSinceNs ?? nowNs
            voices[ssrc]?.queued = queued.suffix(Self.maxQueuedFrames)
        }
        return out
    }

    private func isSlotReady(nowNs: UInt64) -> Bool {
        guard voices.values.contains(where: { !$0.queued.isEmpty }) else { return false }
        if let since = waitingSinceNs, nowNs &- since >= Self.maxWaitNs { return true }
        return !voices.values.contains { $0.queued.isEmpty && !$0.isLate }
    }

    private mutating func takeSlot() -> [Float] {
        var frames: [[Float]] = []
        for ssrc in voices.keys {
            guard var voice = voices[ssrc] else { continue }
            if voice.queued.isEmpty {
                voice.isLate = true
            } else {
                frames.append(voice.queued.removeFirst())
            }
            voices[ssrc] = voice
        }
        return Self.sum(frames)
    }

    /// Clamped only when it is a sum, so a frame alone in its slot leaves
    /// exactly as it arrived.
    private static func sum(_ frames: [[Float]]) -> [Float] {
        guard frames.count > 1 else { return frames.first ?? [] }
        var mixed = [Float](repeating: 0, count: frames.map(\.count).max() ?? 0)
        for frame in frames {
            for i in frame.indices { mixed[i] += frame[i] }
        }
        _ = VoiceReceiveDecisions.clampToUnitRange(&mixed)
        return mixed
    }

    /// Forget every voice and what it had queued — a new session.
    public mutating func reset() {
        voices.removeAll()
        waitingSinceNs = nil
    }
}

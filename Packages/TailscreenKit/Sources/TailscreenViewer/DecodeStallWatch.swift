import Foundation

/// Notices a decoder that has gone silent: frames go in and neither a picture
/// nor an error comes out. `DecodeRecovery` can't see this, since it counts
/// errors. For asynchronous decoders (VideoToolbox); a synchronous one always
/// answers.
///
/// Pure: the caller owns the clock and the locking.
public struct DecodeStallWatch: Equatable, Sendable {
    /// Both must be exceeded, so neither a few slow frames nor a burst after a
    /// quiet spell reads as a stall.
    public static let minUnansweredFrames = 10
    public static let baseWaitNs: UInt64 = 2_000_000_000
    public static let maxWaitNs: UInt64 = 16_000_000_000

    private var unanswered = 0
    private var waitingSinceNs: UInt64 = 0
    /// Stalls since the last picture.
    private var stalls = 0

    public init() {}

    /// How long the decoder may stay silent. Grows with each replacement that
    /// didn't help: a stuck decoder may never free what it holds.
    private var waitNs: UInt64 {
        stalls <= 1 ? Self.baseWaitNs : min(Self.baseWaitNs << UInt64(min(stalls - 1, 8)), Self.maxWaitNs)
    }

    /// Count a frame about to be submitted. Returns nothing while the decoder
    /// is answering, or what to do once it is stalled, in order. A stall always
    /// starts with `.recreateSession`, and the caller must then replace the
    /// decoder.
    public mutating func submitting(nowNs: UInt64) -> [DecodeRecoveryAction] {
        if unanswered == 0 { waitingSinceNs = nowNs }
        unanswered += 1
        guard unanswered > Self.minUnansweredFrames, nowNs &- waitingSinceNs >= waitNs else { return [] }
        stalls += 1
        // This frame is the replacement's first.
        unanswered = 1
        waitingSinceNs = nowNs
        switch stalls {
        case 2: return [.recreateSession, .signalDegraded]
        case 3: return [.recreateSession, .surfaceError]
        default: return [.recreateSession]
        }
    }

    /// An error is an answer too: the decoder is alive, and `DecodeRecovery`
    /// takes it from there.
    public mutating func noteFailure() {
        unanswered = 0
    }

    public mutating func notePicture() {
        unanswered = 0
        stalls = 0
    }
}

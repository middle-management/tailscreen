/// Decides when sound that follows a silence may start: once `durationNs` of it
/// is in hand. `VoiceMixer` pauses every voice for up to 60 ms when one of them
/// mutes, and playback with nothing in reserve falls silent for that long.
///
/// Costs that much delay, so it is the smallest that rides out the pause on a
/// network delivering up to 15 ms unevenly: the 60 ms, the frame that was due,
/// and two more for uneven arrival.
struct PlayoutReserve {
    static let durationNs: UInt64 = 120_000_000

    private var startsAtNs: UInt64?

    /// The first buffer after the queue had been empty.
    mutating func resume(deviceHasRunDry: Bool, nowNs: UInt64) {
        startsAtNs = deviceHasRunDry ? nowNs &+ Self.durationNs : nil
    }

    /// How much longer to hold what is queued; nil to play it now. Bounded by
    /// time as well as depth, so a sound shorter than the reserve still plays.
    mutating func holdNs(queuedSamples: Int, nowNs: UInt64) -> UInt64? {
        guard let startsAtNs else { return nil }
        let queuedNs = UInt64(queuedSamples) * 1_000_000_000 / 48_000
        if queuedNs < Self.durationNs, nowNs < startsAtNs { return startsAtNs - nowNs }
        self.startsAtNs = nil
        return nil
    }
}

import Foundation
import TailscreenProtocol

/// How much of a voice lies above 3 kHz, where a muffled voice has lost it.
/// Measured the same way before the encoder and after the decoder, so the two
/// ends of a call compare: dull at both says the capture side did it, dull only
/// at the far end says something in between did.
///
/// Frames too quiet to be a voice are left out, or the noise between words
/// would decide the reading.
public struct VoiceBrightness: Equatable, Sendable {
    /// Quieter frames than this (RMS, about -46 dBFS) are not measured.
    public static let quietestRMS = 0.005
    static let splitHz = 3_000.0
    /// Lowest reading: below this it is the filter's leakage, not the voice.
    static let floorDb = -60.0
    /// Each frame is filtered from rest, so that frames of several speakers can
    /// arrive in any order. This much of it is the filter settling.
    private static let settlingSamples = 144

    private var frames = 0
    private var energy = 0.0
    private var trebleEnergy = 0.0
    private var samples = 0

    public init() {}

    public struct Reading: Equatable, Sendable {
        /// How much sound was measured.
        public var voiceMs: Int
        /// Energy above 3 kHz against all of it. Lower is duller.
        public var trebleDb: Double
        public var levelDb: Double
    }

    public static func isAudible(_ frame: [Float]) -> Bool {
        guard !frame.isEmpty else { return false }
        let squares = frame.reduce(0.0) { $0 + Double($1) * Double($1) }
        return squares / Double(frame.count) >= quietestRMS * quietestRMS
    }

    /// Add one 20 ms frame of 48 kHz mono.
    public mutating func add(_ frame: [Float]) {
        guard frame.count > Self.settlingSamples, Self.isAudible(frame) else { return }
        // Two passes of a second-order Butterworth high-pass.
        var first = HighPass()
        var second = HighPass()
        for (index, sample) in frame.enumerated() {
            let treble = second.next(first.next(Double(sample)))
            guard index >= Self.settlingSamples else { continue }
            energy += Double(sample) * Double(sample)
            trebleEnergy += treble * treble
            samples += 1
        }
        frames += 1
    }

    /// This window's reading, or nil if nothing was loud enough. Starts the next.
    public mutating func take() -> Reading? {
        defer { self = VoiceBrightness() }
        guard frames > 0, energy > 0 else { return nil }
        let treble = 10 * log10(max(trebleEnergy / energy, 1e-12))
        return Reading(
            voiceMs: frames * 20,
            trebleDb: max(treble, Self.floorDb),
            levelDb: 10 * log10(energy / Double(samples)))
    }

    private struct HighPass {
        private static let coefficients: (b: Double, a1: Double, a2: Double) = {
            let k = tan(.pi * splitHz / Double(AudioInputFormat.wire.sampleRate))
            let norm = 1 / (1 + k * 2.0.squareRoot() + k * k)
            return (norm, 2 * (k * k - 1) * norm, (1 - k * 2.0.squareRoot() + k * k) * norm)
        }()
        private var z1 = 0.0
        private var z2 = 0.0

        mutating func next(_ x: Double) -> Double {
            let (b, a1, a2) = Self.coefficients
            let y = b * x + z1
            z1 = -2 * b * x - a1 * y + z2
            z2 = b * x - a2 * y
            return y
        }
    }
}

extension VoiceBrightness.Reading {
    /// `voice_ms`, `treble_db` and `voice_db`, each with `suffix`.
    func fields(suffix: String = "") -> [String: DiagnosticValue] {
        [
            "voice_ms\(suffix)": DiagnosticValue(voiceMs),
            "treble_db\(suffix)": .double((trebleDb * 10).rounded() / 10),
            "voice_db\(suffix)": .double((levelDb * 10).rounded() / 10)
        ]
    }
}

/// An outgoing voice, kept apart by whether this machine was playing sound at
/// the time. Echo cancellation works hardest then, so a voice that is dull or
/// faint only in that half was dulled by it. What is measured there can also be
/// echo that got through.
public struct UplinkBrightness: Equatable, Sendable {
    /// How long after audible sound was queued to play it may still be heard:
    /// the playback queue plus the room.
    static let playbackTailNs: UInt64 = 400_000_000

    private var alone = VoiceBrightness()
    private var overPlayback = VoiceBrightness()
    private var lastPlaybackNs: UInt64?

    public init() {}

    /// Sound was queued for this machine's speakers.
    public mutating func notePlayback(_ frame: [Float], nowNs: UInt64) {
        if VoiceBrightness.isAudible(frame) { lastPlaybackNs = nowNs }
    }

    public mutating func add(_ frame: [Float], nowNs: UInt64) {
        if let last = lastPlaybackNs, nowNs < last + Self.playbackTailNs {
            overPlayback.add(frame)
        } else {
            alone.add(frame)
        }
    }

    /// The window's fields. A half with nothing audible in it is absent.
    public mutating func takeFields() -> [String: DiagnosticValue] {
        var fields = alone.take()?.fields() ?? [:]
        fields.merge(overPlayback.take()?.fields(suffix: "_over_playback") ?? [:]) { $1 }
        return fields
    }
}

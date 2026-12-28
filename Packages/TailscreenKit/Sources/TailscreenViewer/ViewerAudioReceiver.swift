import Foundation
import TailscreenAudio
import TailscreenProtocol

/// A viewer's incoming sound, from packet to playback queue. Safe from any
/// thread, so a transport can hand packets over where it reads them: the rest
/// of `ViewerSession` runs on the UI thread, where voice waits its turn behind
/// drawing (about 20 ms of unevenness on Windows).
public final class ViewerAudioReceiver: Sendable {
    private struct Tally {
        var packets = 0
        var lastArrivalNs: UInt64 = 0
    }

    /// Nil when the host plays no sound.
    private let downlink: VoiceDownlink?
    private let tally = Guarded(Tally())

    init(sink: AudioSink?) {
        guard let sink else {
            downlink = nil
            return
        }
        let downlink = VoiceDownlink()
        // Already one mixed frame per 20 ms slot: `AudioSink` is one device
        // playing in turn, so it could not take each speaker separately.
        downlink.onMixedPCM = { pcm in sink.play(pcm) }
        self.downlink = downlink
    }

    /// Play `packet` if it is sound. False means it is not, and is the caller's
    /// to deliver. Call in arrival order.
    public func take(_ packet: Data, nowNs: UInt64) -> Bool {
        guard !ScreenShareControlMessage.looksLikeControl(packet),
            let (header, _) = RTPHeader.decode(from: packet),
            header.payloadType == RTPHeader.voicePayloadType
                || header.payloadType == RTPHeader.systemAudioPayloadType
        else { return false }
        play(packet, nowNs: nowNs)
        return true
    }

    func play(_ packet: Data, nowNs: UInt64) {
        count(nowNs: nowNs)
        downlink?.ingest(packet, nowNs: nowNs)
    }

    func count(nowNs: UInt64) {
        tally.withLock {
            $0.packets += 1
            $0.lastArrivalNs = nowNs
        }
    }

    var packetCount: Int { tally.withLock { $0.packets } }

    /// When the last sound arrived, 0 before any: sound is a sign of life too.
    public var lastArrivalNs: UInt64 { tally.withLock { $0.lastArrivalNs } }
}

import XCTest

@testable import Tailscreen
@testable import TailscreenProtocol
@testable import TailscreenTransport

final class VoiceChannelTests: XCTestCase {
    func testProcessOutboundFrameEmitsRTPPacket() throws {
        var sent: [Data] = []
        let channel = try VoiceChannel(
            localSSRC: 0xAA,
            onSend: { sent.append($0) }
        )

        channel.isMuted = false

        // 960 samples at 48 kHz = one 20 ms Opus frame.
        let pcm = (0..<960).map { Float(sin(2 * .pi * 440 * Double($0) / 48_000)) }
        channel.processOutboundFrame(pcm)
        channel.flushForTesting()

        XCTAssertEqual(sent.count, 1, "one frame should produce one RTP packet")

        // Packet PT must be 98 and SSRC must match.
        let parsed = AudioRTPDepacketizer().unpack(sent[0])
        XCTAssertEqual(parsed?.payloadType, 98)
        XCTAssertEqual(parsed?.ssrc, 0xAA)
        XCTAssertGreaterThan(parsed?.au.count ?? 0, 0)
    }

    func testInboundDecodesPerSSRC() throws {
        var sent: [Data] = []
        let speaker = try VoiceChannel(
            localSSRC: 0xBB,
            onSend: { sent.append($0) }
        )
        speaker.isMuted = false
        let pcm = (0..<960).map { Float(sin(2 * .pi * 440 * Double($0) / 48_000)) }
        // A short stream (the decoder is stateful; Opus has no priming drop).
        for _ in 0..<5 { speaker.processOutboundFrame(pcm) }
        speaker.flushForTesting()
        XCTAssertGreaterThanOrEqual(sent.count, 3)

        let listener = try VoiceChannel(
            localSSRC: 0xCC,
            onSend: { _ in }
        )
        var receivedAnyPCM = false
        listener.onMixedPCM = { samples in
            if !samples.isEmpty { receivedAnyPCM = true }
        }
        for packet in sent {
            listener.receive(packet)
        }
        listener.flushForTesting()
        XCTAssertTrue(receivedAnyPCM, "listener should decode and surface PCM")
    }

    /// Two remote voices at once — a sharer hearing two viewers — must reach
    /// `MicCapture` as ONE frame per 20 ms slot. Per-SSRC emission handed the
    /// single player node two interleaved 50 Hz streams, which it played in
    /// turn (garbled) and which doubled the pending depth past the overrun
    /// cap. The slot rule itself is pinned sample-exact in the package's
    /// `VoiceMixerTests`; this pins that the channel's voice path goes
    /// through it. Timing rides the real uptime clock here (`receive` reads
    /// it), so the assertion is the rate, not an exact count.
    func testTwoRemoteVoicesAreMixedNotInterleaved() throws {
        let frames = 20
        let a = try encodedPackets(count: frames, ssrc: 0x11)
        let b = try encodedPackets(count: frames, ssrc: 0x22)
        try XCTSkipIf(a.count < frames || b.count < frames, "Opus encoder produced no usable output on this host")

        let listener = try VoiceChannel(localSSRC: 0x33, onSend: { _ in })
        var emitted = 0
        listener.onMixedPCM = { samples in
            XCTAssertEqual(samples.count, VoiceChannel.samplesPerFrame)
            emitted += 1
        }
        for i in 0..<frames {
            listener.receive(a[i])
            listener.receive(b[i])
        }
        listener.flushForTesting()
        XCTAssertLessThan(emitted, 2 * frames, "two voices must not double the frame rate")
        XCTAssertGreaterThanOrEqual(emitted, frames - 1, "every slot still plays")
    }

    func testMutedDoesNotSend() throws {
        var sent: [Data] = []
        let channel = try VoiceChannel(
            localSSRC: 1,
            onSend: { sent.append($0) }
        )
        channel.isMuted = true

        let pcm = [Float](repeating: 0, count: 960)
        channel.processOutboundFrame(pcm)
        channel.flushForTesting()

        XCTAssertEqual(sent.count, 0)
    }

    /// Encode `count` sine frames on a throwaway speaker channel and return
    /// the RTP packets it emitted (one per frame — Opus has no priming drop).
    private func encodedPackets(count: Int, ssrc: UInt32) throws -> [Data] {
        var sent: [Data] = []
        let speaker = try VoiceChannel(
            localSSRC: ssrc,
            onSend: { sent.append($0) }
        )
        speaker.isMuted = false
        for frame in 0..<count {
            speaker.processOutboundFrame(
                (0..<960).map { Float(0.5 * sin(2 * .pi * 440 * Double(frame * 960 + $0) / 48_000)) })
        }
        speaker.flushForTesting()
        return sent
    }

    /// End-to-end resilience: packetize → seeded loss/reorder/dup via
    /// `LossyChannel` → `receive`. Concealment must fill the gaps and the
    /// pipeline must keep flowing (never wedge).
    func testLossyChannelConcealsAndKeepsFlowing() throws {
        let sent = try encodedPackets(count: 100, ssrc: 0x11)
        // Opus is software-only, so it always encodes; the skip guard is kept
        // as a defensive mirror of the video path's runner-quirk policy.
        try XCTSkipIf(sent.count < 50, "Opus encoder produced no usable output on this host")

        var impaired = LossyChannel(seed: 7, lossRate: 0.1, dupRate: 0.05, reorderWindow: 3)
        let received = impaired.transmit(sent)

        let listener = try VoiceChannel(localSSRC: 0x22, onSend: { _ in })
        var totalSamples = 0
        listener.onMixedPCM = { totalSamples += $0.count }
        for packet in received { listener.receive(packet) }
        listener.flushForTesting()

        let stats = listener.currentStats
        XCTAssertGreaterThan(stats.concealedFrames, 0, "10% seeded loss must trigger concealment")
        XCTAssertLessThanOrEqual(
            stats.discontinuities, 5, "small gaps must be concealed, not resynced")
        // Concealment fills the gaps (capped at 2 frames per gap so
        // the fill can't overrun the playback queue), so total output should
        // approximate the sent duration (decoder priming may eat a frame;
        // late reordered packets are dropped as stale after their gap was
        // concealed).
        XCTAssertGreaterThanOrEqual(
            totalSamples, sent.count * 960 * 7 / 10, "audio flow wedged under impairment")
    }

    /// A decoder-init failure record whose cooldown has elapsed must not
    /// block the SSRC, and a successful decode must clear the record.
    func testFailureRecordClearsAfterSuccessfulDecode() throws {
        let sent = try encodedPackets(count: 5, ssrc: 0xBB)
        try XCTSkipIf(sent.count < 3, "Opus encoder produced no usable output on this host")

        let listener = try VoiceChannel(localSSRC: 0xCC, onSend: { _ in })
        // Cooldown long elapsed: machine uptime is comfortably past 5 s by
        // the time xctest runs.
        listener.injectDecoderFailureForTesting(
            ssrc: 0xBB,
            record: VoiceChannel.DecoderFailureRecord(consecutiveInitFailures: 1, lastFailureNs: 1)
        )
        var receivedAnyPCM = false
        listener.onMixedPCM = { samples in
            if !samples.isEmpty { receivedAnyPCM = true }
        }
        for packet in sent { listener.receive(packet) }
        listener.flushForTesting()

        XCTAssertTrue(receivedAnyPCM, "an elapsed cooldown must allow the retry")
        XCTAssertNil(
            listener.decoderFailuresForTesting[0xBB],
            "a successful decode must clear the failure record")
    }

    /// Packets from an SSRC inside its failure cooldown are dropped without
    /// touching the decoder, and the record survives.
    func testFailureRecordDropsPacketsInsideCooldown() throws {
        let sent = try encodedPackets(count: 5, ssrc: 0xBB)
        try XCTSkipIf(sent.count < 3, "Opus encoder produced no usable output on this host")

        let listener = try VoiceChannel(localSSRC: 0xCC, onSend: { _ in })
        let now = DispatchTime.now().uptimeNanoseconds
        listener.injectDecoderFailureForTesting(
            ssrc: 0xBB,
            record: VoiceChannel.DecoderFailureRecord(consecutiveInitFailures: 1, lastFailureNs: now)
        )
        var receivedAnyPCM = false
        listener.onMixedPCM = { samples in
            if !samples.isEmpty { receivedAnyPCM = true }
        }
        for packet in sent { listener.receive(packet) }
        listener.flushForTesting()

        XCTAssertFalse(receivedAnyPCM, "packets inside the cooldown must be dropped")
        XCTAssertEqual(
            listener.decoderFailuresForTesting[0xBB],
            VoiceChannel.DecoderFailureRecord(consecutiveInitFailures: 1, lastFailureNs: now),
            "dropping packets must not mutate the failure record")
    }

    /// Packets dropped by the decoder-failure gate must still advance the
    /// per-SSRC sequence baseline, so the first packet after the cooldown
    /// is not misread as a gap (spurious discontinuity / concealment).
    func testGateDroppedPacketsKeepSequenceBaseline() throws {
        let sent = try encodedPackets(count: 12, ssrc: 0xBB)
        try XCTSkipIf(sent.count < 10, "Opus encoder produced no usable output on this host")

        let listener = try VoiceChannel(localSSRC: 0xCC, onSend: { _ in })
        var receivedAnyPCM = false
        listener.onMixedPCM = { samples in
            if !samples.isEmpty { receivedAnyPCM = true }
        }
        // Establish a healthy baseline with the first two packets.
        for packet in sent.prefix(2) { listener.receive(packet) }
        listener.flushForTesting()
        // Gate the SSRC (inside cooldown) and feed the middle packets —
        // all dropped, but the baseline must keep advancing. Without the
        // fix, this 8-packet hole reads as a discontinuity afterwards.
        listener.injectDecoderFailureForTesting(
            ssrc: 0xBB,
            record: VoiceChannel.DecoderFailureRecord(
                consecutiveInitFailures: 1,
                lastFailureNs: DispatchTime.now().uptimeNanoseconds
            )
        )
        for packet in sent.dropFirst(2).dropLast(2) { listener.receive(packet) }
        listener.flushForTesting()
        // Cooldown long elapsed: the tail packets flow again.
        listener.injectDecoderFailureForTesting(
            ssrc: 0xBB,
            record: VoiceChannel.DecoderFailureRecord(consecutiveInitFailures: 1, lastFailureNs: 1)
        )
        for packet in sent.suffix(2) { listener.receive(packet) }
        listener.flushForTesting()

        let stats = listener.currentStats
        XCTAssertEqual(stats.discontinuities, 0, "contiguous sequence must not resync after the gate")
        XCTAssertEqual(stats.concealedFrames, 0, "contiguous sequence must not conceal after the gate")
        XCTAssertTrue(receivedAnyPCM, "the retry after the cooldown must decode")
    }

    /// `concealedFrames` counts fill frames actually *emitted* — with
    /// no PCM sink attached nothing is emitted, so nothing is counted.
    func testConcealedFramesCountsOnlyEmittedFrames() throws {
        let sent = try encodedPackets(count: 10, ssrc: 0xBB)
        try XCTSkipIf(sent.count < 6, "Opus encoder produced no usable output on this host")

        let listener = try VoiceChannel(localSSRC: 0xCC, onSend: { _ in })
        // No onMixedPCM sink. Drop one packet mid-stream to force a gap.
        for (index, packet) in sent.enumerated() where index != 3 {
            listener.receive(packet)
        }
        listener.flushForTesting()
        XCTAssertEqual(
            listener.currentStats.concealedFrames, 0,
            "concealment that emitted nothing must not be counted")
    }

    /// Concealment per gap is capped below the playback queue's slack
    /// (`playbackSlackBuffers - 1` frames) so the fill can never
    /// overrun-drop the gap's next real decoded frame.
    func testConcealmentEmissionIsCappedPerGap() throws {
        let sent = try encodedPackets(count: 12, ssrc: 0xBB)
        try XCTSkipIf(sent.count < 10, "Opus encoder produced no usable output on this host")

        let listener = try VoiceChannel(localSSRC: 0xCC, onSend: { _ in })
        listener.onMixedPCM = { _ in }
        // Drop 4 consecutive packets: gapAction wants 4 concealment
        // frames, but emission must cap at playbackSlackBuffers - 1 == 2.
        for (index, packet) in sent.enumerated() where !(4...7).contains(index) {
            listener.receive(packet)
        }
        listener.flushForTesting()
        let stats = listener.currentStats
        XCTAssertEqual(stats.concealedFrames, VoiceChannel.playbackSlackBuffers - 1)
        XCTAssertEqual(stats.discontinuities, 0, "a 4-packet gap is still a concealed gap, not a resync")
    }

    /// A lost packet must sound like the voice carrying on, not like a hole.
    func testALostPacketIsFilledWithSoundNotSilence() throws {
        let sent = try encodedPackets(count: 12, ssrc: 0xBB)
        try XCTSkipIf(sent.count < 12, "Opus encoder produced no usable output on this host")

        func heard(lost: Set<Int>) throws -> [[Float]] {
            let listener = try VoiceChannel(localSSRC: 0xCC, onSend: { _ in })
            var heard: [[Float]] = []
            listener.onMixedPCM = { heard.append($0) }
            for (index, packet) in sent.enumerated() where !lost.contains(index) {
                listener.receive(packet)
            }
            listener.flushForTesting()
            return heard
        }
        func loudness(_ samples: ArraySlice<Float>) -> Float {
            sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
        }
        let whole = try heard(lost: [])
        let patched = try heard(lost: [6])
        XCTAssertEqual(patched.count, whole.count, "one fill frame for one lost frame")
        guard patched.count == whole.count, whole.count > 7 else { return }
        XCTAssertGreaterThan(loudness(patched[6][...]), loudness(whole[6][...]) / 2, "the lost frame")
        // Only the first few samples: Opus versions differ over the rest of the frame.
        XCTAssertGreaterThan(
            loudness(patched[7].prefix(16)), loudness(whole[7].prefix(16)) / 2,
            "the frame after it must not fade in")
    }
}

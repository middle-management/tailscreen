import Foundation

/// Grades one call from the bundles its machines recorded: was it any good,
/// and if not, why. The merge says what happened in order; this says whether
/// it was acceptable, so a script can gate on it.
///
/// **Never passes on absence.** A call with nothing to judge is
/// ``Outcome/inconclusive``, and each thing that could not be judged is named
/// in ``Report/notJudged`` — a missing microphone row must not read as good sound.
public enum DiagnosticsVerdict {

    public enum Outcome: String, Sendable, Equatable {
        case pass
        case fail
        case inconclusive
    }

    public enum Area: String, Sendable, Equatable {
        case connection
        case video
        case audio
        case lag
    }

    public struct Finding: Sendable, Equatable {
        /// A `false` is worth reading but does not fail the call.
        public var isFailure: Bool
        public var area: Area
        /// The machine whose bundle shows it.
        public var device: String
        public var message: String
    }

    public struct Report: Sendable, Equatable {
        public var outcome: Outcome
        /// Failures first, otherwise in the order they were checked.
        public var findings: [Finding]
        public var notJudged: [String]
        /// Which call was graded, and how the bundles were matched up.
        public var notes: [String]
    }

    /// The limits a call is held to. Starting points taken from the numbers in
    /// the rc.14–rc.18 reports, not from a labelled set of good and bad calls.
    public struct Thresholds: Sendable, Equatable {
        /// Dropped, starved or concealed 20 ms frames that make one window bad.
        /// A 5 s window holds 250 frames, so 3 is about 1%.
        public var audioGlitchesPerWindow: Int64 = 3
        /// Share of windows that may be bad before the call fails / is flagged.
        public var failShare = 0.25
        public var warnShare = 0.10
        /// Residual loss (after recovery) that makes one window bad, in percent.
        public var lossPercent = 3.0
        /// Keyframe requests that make one 5 s window bad: loss is being
        /// answered with whole pictures instead of repairs.
        public var keyframeRequestsPerWindow: Int64 = 5
        public var rttFailMs: Int64 = 500
        public var rttWarnMs: Int64 = 250
        public var firstFrameWarnMs: Int64 = 5_000
        /// Fewer windows than this is too short to call good (10 s).
        public var minimumWindows = 2

        public init() {}
    }

    public static func evaluate(
        _ bundles: [DiagnosticsBundle], thresholds: Thresholds = Thresholds()
    ) -> Report {
        var grader = Grader(limits: thresholds)
        grader.grade(bundles)
        return grader.report()
    }

    /// Plain text, verdict on the first line.
    public static func render(_ report: Report) -> String {
        var out: [String] = []
        switch report.outcome {
        case .pass: out.append("PASS: nothing wrong in what was recorded")
        case .fail:
            let count = report.findings.filter(\.isFailure).count
            out.append("FAIL: \(count) problem\(count == 1 ? "" : "s")")
        case .inconclusive: out.append("INCONCLUSIVE: not enough recorded to call this good")
        }
        for finding in report.findings {
            out.append(
                "  \(finding.isFailure ? "FAIL" : "warn")  \(finding.area.rawValue)  "
                    + "[\(finding.device)] \(finding.message)")
        }
        if !report.notJudged.isEmpty {
            out.append("Not judged:")
            out += report.notJudged.map { "  \($0)" }
        }
        if !report.notes.isEmpty {
            out.append("Notes:")
            out += report.notes.map { "  \($0)" }
        }
        return out.joined(separator: "\n") + "\n"
    }

    // MARK: - Choosing the call

    /// The part of one bundle that belongs to the graded call.
    struct Side {
        var device: String
        var events: [DiagnosticEvent]
        /// The viewer's address as this sharer knows it, when the pairing
        /// identified it; rows about other viewers are then left out.
        var viewerAddr: DiagnosticValue?

        func all(_ name: DiagnosticEventName, _ role: DiagnosticRole? = nil) -> [DiagnosticEvent] {
            events.filter { event in
                guard event.name == name.rawValue, role == nil || event.role == role else {
                    return false
                }
                guard let viewerAddr, event.role == .sharer, let addr = event.fields["addr"] else {
                    return true
                }
                return addr == viewerAddr
            }
        }

        func has(_ name: DiagnosticEventName, _ role: DiagnosticRole? = nil) -> Bool {
            !all(name, role).isEmpty
        }
    }

    /// Events that mean a session was a call, or an attempt at one.
    private static let callNames: Set<String> = Set(
        [
            DiagnosticEventName.helloSent, .helloAckReceived, .helloReceived, .helloAckSent,
            .viewerAdmitted, .captureFailed
        ].map(\.rawValue))

    private static func callSessions(of bundle: DiagnosticsBundle) -> [UInt32] {
        Set(bundle.events.filter { callNames.contains($0.name) }.map(\.session)).sorted()
    }

    /// SSRCs restart with each share, so the number alone can match two
    /// unrelated calls. Handshakes further apart than this are not the same
    /// one, allowing for machines whose clocks disagree.
    private static let sameCallWindow: TimeInterval = 120

    struct Pairing {
        var viewerSession: UInt32
        var sharerSession: UInt32
        var addr: DiagnosticValue?
    }

    /// The latest handshake both bundles recorded.
    static func pair(viewer: DiagnosticsBundle, sharer: DiagnosticsBundle) -> Pairing? {
        let acksSent = sharer.events.filter {
            $0.name == DiagnosticEventName.helloAckSent.rawValue
        }
        for received in viewer.events.reversed()
        where received.name == DiagnosticEventName.helloAckReceived.rawValue {
            guard let ssrc = received.fields["ssrc"] else { continue }
            let distance = { (sent: DiagnosticEvent) in
                abs(sent.wallClock.timeIntervalSince(received.wallClock))
            }
            let best = acksSent.filter { $0.fields["ssrc"] == ssrc }
                .min { distance($0) < distance($1) }
            if let best, distance(best) <= sameCallWindow {
                return Pairing(
                    viewerSession: received.session, sharerSession: best.session,
                    addr: best.fields["addr"])
            }
        }
        return nil
    }

    // MARK: - Grading

    private struct Grader {
        let limits: Thresholds
        var findings: [Finding] = []
        var notJudged: [String] = []
        var notes: [String] = []
        /// Something was measured long enough to call the picture good.
        var judgedVideo = false
        var judgedLag = false

        init(limits: Thresholds) { self.limits = limits }

        mutating func add(_ area: Area, _ side: Side, failure: Bool, _ message: String) {
            findings.append(
                Finding(isFailure: failure, area: area, device: side.device, message: message))
        }

        mutating func grade(_ bundles: [DiagnosticsBundle]) {
            for bundle in bundles {
                if !bundle.header.wasRecording && bundle.events.isEmpty {
                    notes.append("\(bundle.header.device): recording was off, so its file is empty.")
                }
                if bundle.header.droppedCount > 0 {
                    notes.append(
                        "\(bundle.header.device): \(bundle.header.droppedCount) events were dropped, "
                            + "so part of a long session is missing.")
                }
            }
            let sides = chooseSides(bundles)
            for (index, side) in sides.enumerated() {
                if side.has(.helloSent, .viewer) || side.has(.helloAckReceived, .viewer) {
                    // By position: two instances on one machine share a name.
                    let others = sides.indices.filter { $0 != index }
                    gradeViewer(side, opposite: others.first.map { sides[$0] })
                }
                gradeSharer(side)
                gradeAudio(side)
                gradeFaults(side)
            }
            if !judgedVideo { notJudged.append("video: no viewer recording long enough to judge") }
            if !judgedLag { notJudged.append("lag: no sharer recording with a measured round trip") }
            if !sides.contains(where: { $0.has(.audioSummary) }) {
                notJudged.append("audio: no audio was running, or this build did not record it")
            }
        }

        /// The graded slice of each bundle: the call two bundles share when
        /// there is one, otherwise each bundle's own latest.
        private mutating func chooseSides(_ bundles: [DiagnosticsBundle]) -> [Side] {
            if bundles.count == 2 {
                for (viewer, sharer) in [(bundles[0], bundles[1]), (bundles[1], bundles[0])] {
                    guard let pairing = DiagnosticsVerdict.pair(viewer: viewer, sharer: sharer)
                    else { continue }
                    notes.append(
                        "Graded the latest call both files recorded "
                            + "(\(viewer.header.device) watching \(sharer.header.device)).")
                    return [
                        slice(viewer, session: pairing.viewerSession),
                        slice(sharer, session: pairing.sharerSession, addr: pairing.addr)
                    ]
                }
                notes.append(
                    "The two files share no completed handshake: either the call never "
                        + "connected or they are from different calls. Each was graded alone.")
            }
            return bundles.compactMap { bundle in
                let sessions = DiagnosticsVerdict.callSessions(of: bundle)
                guard let latest = sessions.last else {
                    notes.append("\(bundle.header.device): no call in this file.")
                    return nil
                }
                if sessions.count > 1 {
                    notes.append(
                        "\(bundle.header.device): graded the last of \(sessions.count) calls.")
                }
                return slice(bundle, session: latest)
            }
        }

        private func slice(
            _ bundle: DiagnosticsBundle, session: UInt32, addr: DiagnosticValue? = nil
        ) -> Side {
            Side(
                device: bundle.header.device,
                events: bundle.events.filter { $0.session == session }, viewerAddr: addr)
        }

        // MARK: Viewer

        private mutating func gradeViewer(_ side: Side, opposite: Side?) {
            guard side.has(.helloAckReceived, .viewer) else {
                gradeFailedJoin(side, opposite: opposite)
                return
            }
            if let ack = side.all(.helloAckReceived, .viewer).last,
                ack.string("server_caps") == "none"
            {
                add(
                    .connection, side, failure: true,
                    "the sharer answered without its features (drawing, remote control and loss "
                        + "recovery are off); it most likely never got this viewer's HELLO")
            }

            let windows = side.all(.transportSummary, .viewer)
            if let first = side.all(.decodeFirstFrame, .viewer).first {
                if let ms = first.int("ms_since_ack"), ms > limits.firstFrameWarnMs {
                    add(.video, side, failure: false, "the first picture took \(seconds(ms))")
                }
            } else if windows.contains(where: { ($0.int("frames_total") ?? 0) > 0 }) {
                // The first-frame event was evicted or predates this build.
            } else if windows.count >= limits.minimumWindows {
                add(.video, side, failure: true, "connected but never showed a picture")
            }
            if side.has(.videoStalled, .viewer) {
                add(.video, side, failure: true, "the picture stalled and did not recover")
            }

            guard windows.count >= limits.minimumWindows else { return }
            judgedVideo = true
            let lossPercent = limits.lossPercent
            // Packets arriving is what separates a freeze from a still screen.
            gradeShare(
                windows, .video, side, "the picture froze while video was still arriving"
            ) { ($0.int("aus") ?? 0) > 0 && $0.int("frames") == 0 && ($0.int("frames_total") ?? 0) > 0 }
            gradeShare(
                windows, .video, side, "over \(Int(lossPercent))% of video was lost for good"
            ) { Double($0.int("loss_q8") ?? 0) * 100 / 255 > lossPercent }
            let requestLimit = limits.keyframeRequestsPerWindow
            gradeShare(
                windows, .video, side, "the picture kept having to be sent again in full"
            ) { ($0.int("plis_sent") ?? 0) >= requestLimit }
            let quiet = windows.filter { $0.int("video_packets") == 0 }.count
            if Double(quiet) / Double(windows.count) >= limits.failShare {
                notJudged.append(
                    "video: none arrived in \(quiet) of \(windows.count) windows; a still screen and "
                        + "a stopped share look the same here")
            }
        }

        private mutating func gradeFailedJoin(_ side: Side, opposite: Side?) {
            let attempts = side.all(.helloSent, .viewer).count
            let message: String
            if side.has(.helloDeniedReceived, .viewer) {
                message = "the sharer declined this viewer"
            } else if side.has(.helloPendingReceived, .viewer) {
                message = "this viewer waited for approval and was never let in"
            } else if let opposite, !opposite.has(.helloReceived, .sharer) {
                message = "\(opposite.device) never got the HELLO (attempts: \(attempts))"
            } else {
                message = "never connected: the HELLO got no answer (attempts: \(attempts))"
            }
            add(.connection, side, failure: true, message)
        }

        /// From the sharer's rows only: the viewer's `rtt_ms` is a 60 ms
        /// placeholder until a retransmit has been timed.
        ///
        /// By the lowest reading, because builds up to 0.10.0-rc.19 could
        /// record up to a second of holding time as round trip on a fast link.
        private mutating func gradeRoundTrip(_ windows: [DiagnosticEvent], _ side: Side) {
            // Zero means "not measured", which is not the same as fast.
            let samples = windows.compactMap { $0.int("rtt_ms") }.filter { $0 > 0 }
            guard samples.count >= limits.minimumWindows, let lowest = samples.min() else { return }
            judgedLag = true
            if lowest > limits.rttWarnMs {
                add(
                    .lag, side, failure: lowest > limits.rttFailMs,
                    "the round trip never dropped below \(lowest) ms")
            }
        }

        // MARK: Sharer

        private mutating func gradeSharer(_ side: Side) {
            let failures = side.all(.captureFailed)
            if !failures.isEmpty {
                add(
                    .video, side, failure: true,
                    "screen capture failed\(list(failures.compactMap { $0.string("reason") }))")
            }
            // Bundles are read by builds of any age: only a reason known to
            // be deliberate is excused.
            let restarts = side.all(.captureRestarted).filter {
                $0.string("reason").flatMap(CaptureRestartReason.init(rawValue:))?.isPlanned != true
            }
            if !restarts.isEmpty {
                add(
                    .video, side, failure: false,
                    "screen capture broke and restarted \(times(restarts.count))"
                        + list(restarts.compactMap { $0.string("reason") }))
            }
            if side.all(.viewerDisconnected, .sharer).contains(where: {
                $0.string("reason") == "idle_timeout"
            }) {
                add(.connection, side, failure: true, "a viewer went silent and was timed out")
            }
            // The last ack: a viewer whose HELLO was lost resends it and recovers.
            if side.all(.helloAckSent, .sharer).last?.string("server_caps")?.hasPrefix("none") == true {
                add(
                    .connection, side, failure: false,
                    "a viewer joined without announcing its features: an old build, or a lost HELLO")
            }

            let windows = side.all(.transportSummary, .sharer)
            guard windows.count >= limits.minimumWindows else { return }
            gradeRoundTrip(windows, side)
            // Only a viewer that has reported before can be said to have stopped.
            gradeShare(
                windows, .connection, side, "a viewer stopped reporting back", failing: false
            ) { $0.has("rr_received", true) && $0.has("rr_fresh", false) }
            gradeShare(
                windows, .video, side, "quality was cut to under a quarter of normal", failing: false
            ) {
                guard let rate = $0.int("bitrate_kbps"), let full = $0.int("baseline_kbps"), full > 0
                else { return false }
                return rate * 4 < full
            }
        }

        // MARK: Audio

        private mutating func gradeAudio(_ side: Side) {
            if side.has(.micFailed) {
                add(.audio, side, failure: true, "the microphone could not be opened")
            }
            let limit = limits.audioGlitchesPerWindow
            let heard = side.all(.audioSummary)
            if heard.count >= limits.minimumWindows {
                if heard.contains(where: { $0.int("underruns") != nil }) {
                    gradeShare(heard, .audio, side, "sound ran dry") {
                        ($0.int("underruns") ?? 0) >= limit
                    }
                    gradeShare(heard, .audio, side, "sound that had arrived was thrown away") {
                        ($0.int("overruns") ?? 0) >= limit
                    }
                } else {
                    notJudged.append("audio: \(side.device) does not count playback gaps")
                }
                gradeShare(heard, .audio, side, "lost voice was papered over") {
                    ($0.int("concealed") ?? 0) >= limit
                }
                gradeShare(heard, .audio, side, "incoming sound was distorted", failing: false) {
                    ($0.int("clamped") ?? 0) + ($0.int("sys_clamped") ?? 0) >= limit
                }
            }

            let sent = side.all(.audioUplinkSummary)
            let live = sent.filter { $0.has("muted", false) }
            if live.count >= limits.minimumWindows {
                gradeShare(live, .audio, side, "the microphone was on but delivered silence") {
                    $0.double("peak_level") == 0
                }
                gradeShare(live, .audio, side, "the microphone was too loud and clipped", failing: false) {
                    ($0.int("clipped") ?? 0) >= limit
                }
                gradeShare(live, .audio, side, "captured voice was not sent") {
                    ($0.int("encode_failures") ?? 0) + ($0.int("withheld") ?? 0) >= limit
                }
            } else if !sent.isEmpty && live.isEmpty {
                notes.append("\(side.device): the microphone was muted throughout.")
            }
        }

        private mutating func gradeFaults(_ side: Side) {
            for loop in side.all(.receiveLoopFailed) {
                if loop.has("share_ended", false) {
                    add(
                        .connection, side, failure: false,
                        "the share link's connection failed; the rest of the share went on")
                } else {
                    add(.connection, side, failure: true, "the network connection failed mid-call")
                }
            }
            let faults = side.all(.faultSurfaced)
            guard !faults.isEmpty else { return }
            add(
                .connection, side, failure: false,
                "the app showed an error \(times(faults.count))"
                    + list(faults.compactMap { $0.string("code") }))
        }

        // MARK: Shared

        /// Judge by how much of the call was bad, not by a total: one rough
        /// patch and a problem that never stopped can add up to the same number.
        private mutating func gradeShare(
            _ windows: [DiagnosticEvent], _ area: Area, _ side: Side, _ what: String,
            failing: Bool = true, where isBad: (DiagnosticEvent) -> Bool
        ) {
            let bad = windows.filter(isBad).count
            let share = Double(bad) / Double(windows.count)
            guard share >= limits.warnShare else { return }
            add(
                area, side, failure: failing && share >= limits.failShare,
                "\(what) in \(bad) of \(windows.count) windows")
        }

        private func times(_ count: Int) -> String { count == 1 ? "once" : "\(count) times" }

        private func list(_ reasons: [String]) -> String {
            let unique = Set(reasons).sorted()
            return unique.isEmpty ? "" : " (\(unique.joined(separator: ", ")))"
        }

        private func seconds(_ ms: Int64) -> String {
            String(format: "%.1f s", Double(ms) / 1000)
        }

        func report() -> Report {
            let failed = findings.contains(where: \.isFailure)
            return Report(
                outcome: failed ? .fail : (judgedVideo ? .pass : .inconclusive),
                findings: findings.filter(\.isFailure) + findings.filter { !$0.isFailure },
                notJudged: notJudged, notes: notes)
        }
    }
}

extension DiagnosticEvent {
    fileprivate func int(_ key: String) -> Int64? {
        if case .int(let value)? = fields[key] { return value }
        return nil
    }

    /// Accepts an integer too: JSON does not keep `0.0` apart from `0`.
    fileprivate func double(_ key: String) -> Double? {
        switch fields[key] {
        case .double(let value)?: return value
        case .int(let value)?: return Double(value)
        default: return nil
        }
    }

    fileprivate func string(_ key: String) -> String? {
        if case .string(let value)? = fields[key] { return value }
        return nil
    }

    /// False when the field is missing, whichever value is asked for.
    fileprivate func has(_ key: String, _ value: Bool) -> Bool {
        fields[key] == .bool(value)
    }
}

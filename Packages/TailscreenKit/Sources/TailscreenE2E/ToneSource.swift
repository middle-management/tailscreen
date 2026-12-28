import Foundation
import TailscreenAudio

/// A 440 Hz tone in place of a microphone. Paced by the clock rather than by
/// sleeps, as a device is: a late read returns everything heard since the last.
final class ToneSource: BlockingPCMSource {
    let inputFormat = AudioInputFormat(sampleRate: 48_000, channelCount: 1)

    private static let periodNs: UInt64 = 10_000_000
    private static let samplesPerPeriod = 480
    private let clock: () -> UInt64
    private let sleep: (UInt64) -> Void
    private var startNs: UInt64?
    private var periodsRead: UInt64 = 0
    private var samplesRead = 0

    init(
        clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        sleep: @escaping (UInt64) -> Void = { Thread.sleep(forTimeInterval: Double($0) / 1e9) }
    ) {
        self.clock = clock
        self.sleep = sleep
    }

    func readPCM() throws -> CapturedPCM {
        let start = startNs ?? clock()
        startNs = start
        let nextDue = start + (periodsRead + 1) * Self.periodNs
        // One look per turn: the time may pass between two, and `nextDue - now` trap.
        var now = clock()
        while now < nextDue {
            sleep(nextDue - now)
            now = clock()
        }
        let due = (now - start) / Self.periodNs
        let count = Int(due - periodsRead) * Self.samplesPerPeriod
        periodsRead = due
        let samples = (samplesRead..<(samplesRead + count)).map {
            // 1200 samples is a whole number of cycles, so the angle stays small and exact.
            0.3 * Float(sin(2 * .pi * 440 * Double($0 % 1200) / 48_000))
        }
        samplesRead += count
        return CapturedPCM(samples: samples)
    }

    func closePCM() {}
}

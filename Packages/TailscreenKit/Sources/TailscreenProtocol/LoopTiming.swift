import Foundation

/// Temporary measurement, not for shipping: how long each step holds the UI
/// thread. Prints a line per step every 5 s.
public enum LoopTiming {
    private struct State {
        var samples: [String: [Double]] = [:]
        var marks: [String: UInt64] = [:]
        var printedNs: UInt64 = 0
    }
    private static let state = Guarded(State())
    public static let skipped = ProcessInfo.processInfo.environment["TAILSCREEN_TIMING_SKIP"] ?? ""

    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    public static func add(_ name: String, sinceNs: UInt64) {
        let now = now()
        add(name, ms: now > sinceNs ? Double(now - sinceNs) / 1e6 : 0)
    }

    public static func time<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let start = now()
        defer { add(name, sinceNs: start) }
        return try body()
    }

    /// The first `begin` since the last `end` counts.
    public static func begin(_ name: String) {
        let now = now()
        state.withLock { if $0.marks[name] == nil { $0.marks[name] = now } }
    }

    public static func end(_ name: String) {
        guard let start = state.withLock({ $0.marks.removeValue(forKey: name) }) else { return }
        add(name, sinceNs: start)
    }

    /// Time since the last call with this name.
    public static func gap(_ name: String) {
        let now = now()
        guard let last = state.withLock({ $0.marks.updateValue(now, forKey: name) }) else { return }
        add(name, sinceNs: last)
    }

    /// How late work queued for the main thread starts.
    public static func watchMainQueue() {
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 0.01)
                let queued = now()
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    add("main.late", sinceNs: queued)
                    done.signal()
                }
                done.wait()
            }
        }
    }

    private static func add(_ name: String, ms: Double) {
        let now = now()
        let due = state.withLock { s -> [String: [Double]]? in
            s.samples[name, default: []].append(ms)
            if s.printedNs == 0 { s.printedNs = now }
            guard now > s.printedNs, now - s.printedNs > 5_000_000_000 else { return nil }
            s.printedNs = now
            defer { s.samples = [:] }
            return s.samples
        }
        guard let due else { return }
        var text = ""
        for (name, values) in due.sorted(by: { $0.key < $1.key }) {
            let sorted = values.sorted()
            func at(_ q: Double) -> String {
                String(format: "%.2f", sorted[Int(Double(sorted.count - 1) * q)])
            }
            let sum = String(format: "%.0f", values.reduce(0, +))
            text += "TIMING \(name) n=\(values.count) sum=\(sum) p50=\(at(0.5)) p95=\(at(0.95)) max=\(at(1))\n"
        }
        FileHandle.standardError.write(Data(text.utf8))
    }
}

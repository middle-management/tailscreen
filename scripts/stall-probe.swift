// Temporary: threads that only want to wake every 10 ms, one per priority. A
// gap here is the Mac itself, not Tailscreen.
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
let awake = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .latencyCritical], reason: "timing")
for (name, qos) in [
    ("interactive", QualityOfService.userInteractive), ("initiated", .userInitiated),
    ("default", .default), ("utility", .utility)
] {
    let thread = Thread {
        var last = DispatchTime.now().uptimeNanoseconds
        while true {
            usleep(10_000)
            let now = DispatchTime.now().uptimeNanoseconds
            if now - last > 70_000_000 {
                let gap = Double(now - last) / 1e9
                print("HOP mac-\(name) \(String(format: "%.3f", Date().timeIntervalSince1970 - gap)) \(Int(gap * 1000))")
            }
            last = now
        }
    }
    thread.qualityOfService = qos
    thread.start()
}
sleep(3600)

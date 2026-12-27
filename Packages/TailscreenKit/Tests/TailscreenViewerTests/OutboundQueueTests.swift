import Foundation
import TailscreenProtocol
import TailscreenViewer
import XCTest

final class OutboundQueueTests: XCTestCase {
    /// The main actor is held for the whole send, as a busy window holds it.
    @MainActor
    func testSendsEverythingInOrderWhileTheMainActorIsBusy() {
        let queue = OutboundQueue()
        let sent = Guarded<[UInt8]>([])
        let allSent = DispatchSemaphore(value: 0)
        let sender = queue.startSending { datagram in
            let count = sent.withLock {
                $0.append(datagram[datagram.startIndex])
                return $0.count
            }
            if count == 200 { allSent.signal() }
        }
        defer { sender.cancel() }

        for value in UInt8(0)..<200 { queue.push(Data([value])) }

        XCTAssertEqual(allSent.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(sent.withLock { $0 }, Array(0..<200))
    }

    func testClosingEndsTheSender() async {
        let queue = OutboundQueue()
        let sender = queue.startSending { _ in }
        queue.close()
        await sender.value
    }
}

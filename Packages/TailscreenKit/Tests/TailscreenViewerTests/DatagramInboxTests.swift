import Foundation
import TailscreenViewer
import XCTest

final class DatagramInboxTests: XCTestCase {
    private func datagram(_ byte: UInt8 = 0) -> DatagramInbox.Datagram {
        DatagramInbox.Datagram(payload: Data([byte]), from: "sharer")
    }

    /// Fails instead of hanging the suite when `wait` never returns.
    private func assertWaitReturns(
        _ inbox: DatagramInbox, line: UInt = #line, while action: () async -> Void = {}
    ) async {
        let returned = expectation(description: "wait returned")
        let waiting = Task {
            await inbox.wait()
            returned.fulfill()
        }
        await action()
        await fulfillment(of: [returned], timeout: 10)
        waiting.cancel()
    }

    func testAPushReleasesAWaitThatHasBegun() async {
        let inbox = DatagramInbox()
        await assertWaitReturns(inbox) {
            try? await Task.sleep(for: .milliseconds(50))
            inbox.push(datagram(7))
        }
        XCTAssertEqual(inbox.drain(max: 10).map(\.payload), [Data([7])])
    }

    func testAPushBeforeTheWaitIsNotMissed() async {
        let inbox = DatagramInbox()
        inbox.push(datagram())
        await assertWaitReturns(inbox)
    }

    func testClosingReleasesEveryWait() async {
        let inbox = DatagramInbox()
        await assertWaitReturns(inbox) {
            try? await Task.sleep(for: .milliseconds(50))
            inbox.close()
        }
        await assertWaitReturns(inbox)
        await assertWaitReturns(inbox)
    }

    /// Otherwise the run loop spins, taking the UI thread with it.
    func testAWaitWithNothingNewKeepsWaiting() async {
        let inbox = DatagramInbox()
        inbox.push(datagram())
        await inbox.wait()
        let early = expectation(description: "returned with nothing new")
        early.isInverted = true
        let waiting = Task {
            await inbox.wait()
            early.fulfill()
        }
        await fulfillment(of: [early], timeout: 0.2)
        inbox.close()
        await waiting.value
    }

    /// No tick here to rescue a lost wake-up: one would hang this for good.
    func testNoWakeUpIsLostWithSeveralThreadsPushing() async {
        let inbox = DatagramInbox(capacity: 100_000)
        let threads = 4
        let each = 5_000
        let done = expectation(description: "everything arrived")
        let consumer = Task {
            var received = 0
            while received < threads * each {
                let batch = inbox.drain(max: 64)
                received += batch.count
                if batch.isEmpty { await inbox.wait() }
            }
            done.fulfill()
        }
        for _ in 0..<threads {
            Thread.detachNewThread {
                for index in 0..<each {
                    inbox.push(DatagramInbox.Datagram(payload: Data(), from: ""))
                    if index % 50 == 0 { Thread.sleep(forTimeInterval: 0.000_1) }
                }
            }
        }
        await fulfillment(of: [done], timeout: 30)
        consumer.cancel()
        XCTAssertEqual(inbox.droppedCount, 0)
    }
}

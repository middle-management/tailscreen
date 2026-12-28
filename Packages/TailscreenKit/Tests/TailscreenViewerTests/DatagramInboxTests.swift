import Foundation
import TailscreenProtocol
import TailscreenViewer
import XCTest

final class DatagramInboxTests: XCTestCase {
    private func datagram(_ byte: UInt8) -> DatagramInbox.Datagram {
        DatagramInbox.Datagram(payload: Data([byte]), from: "sharer")
    }

    func testTheShortcutTakesOnlyWhatItWants() {
        let inbox = DatagramInbox()
        inbox.push(datagram(1))
        let taken = Guarded<[Data]>([])
        inbox.setShortcut { datagram in
            guard datagram.payload == Data([2]) else { return false }
            taken.withLock { $0.append(datagram.payload) }
            return true
        }
        for byte: UInt8 in [2, 3] { inbox.push(datagram(byte)) }
        XCTAssertEqual(taken.withLock { $0 }, [Data([2])])
        XCTAssertEqual(inbox.drain(max: 10).map(\.payload), [Data([1]), Data([3])])
    }

    func testAClosedInboxNoLongerOffersPackets() {
        let inbox = DatagramInbox()
        let offered = Guarded(0)
        inbox.setShortcut { _ in
            offered.withLock { $0 += 1 }
            return true
        }
        inbox.close()
        inbox.push(datagram(1))
        XCTAssertEqual(offered.withLock { $0 }, 0)
        XCTAssertEqual(inbox.depth, 0)
    }

    /// Two hours of a call: the stack in use must not grow with each packet.
    func testALongCallNeedsNoMoreStackThanAShortOne() {
        let inbox = DatagramInbox()
        let address = Guarded<UInt>(0)
        inbox.setShortcut { _ in
            var local = 0
            let here = withUnsafePointer(to: &local) { UInt(bitPattern: $0) }
            address.withLock { $0 = here }
            return true
        }
        let packet = datagram(1)
        inbox.push(packet)
        let first = address.withLock { $0 }
        // Checked along the way, so a regression fails rather than crashes.
        for count in 1...2_000_000 {
            inbox.push(packet)
            guard count % 1_000 == 0 else { continue }
            let now = address.withLock { $0 }
            guard now == first else {
                return XCTFail("\(Int(first) - Int(now)) bytes deeper after \(count) packets")
            }
        }
    }
}

import Foundation
import TailscaleKit
import TailscreenProtocol
import XCTest

@testable import TailscreenTransport

/// The watcher's mask against the real, linked tailscale.com. A mask with a
/// retired bit gets an HTTP 400 for a stream: no peers and no login URL, and
/// nothing but a log line to say so. Needs no control server, because the bus
/// is up as soon as the node's loopback is.
final class IPNBusSubscriptionTests: XCTestCase {
    private actor Recorder: MessageConsumer {
        private(set) var first: Ipn.Notify?
        private(set) var failure: (any Error)?
        func notify(_ notify: Ipn.Notify) { first = first ?? notify }
        func error(_ error: any Error) { failure = failure ?? error }
        var isSettled: Bool { first != nil || failure != nil }
    }

    func testTheBackendAcceptsTheMaskAndSendsASnapshot() async throws {
        let state = FileManager.default.temporaryDirectory
            .appendingPathComponent("tailscreen-ipnbus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }

        let node = try TailscaleNode(
            config: Configuration(
                hostName: "ipnbus-test", path: state.path, authKey: nil,
                controlURL: "http://127.0.0.1:1", ephemeral: true),
            logger: nil)
        let recorder = Recorder()
        let processor = try await LocalAPIClient(localNode: node, logger: nil)
            .watchIPNBus(mask: TailscaleIPNWatcher.busMask, consumer: recorder)

        for _ in 0..<200 where !(await recorder.isSettled) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let first = await recorder.first
        let failure = await recorder.failure
        await processor.cancel()
        try? await node.close()

        XCTAssertNil(failure)
        XCTAssertNotNil(first?.InitialStatus)
    }
}

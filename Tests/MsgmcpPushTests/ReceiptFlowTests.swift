import Foundation
import XCTest
@testable import MsgmcpCDP
@testable import MsgmcpPush

final class ReceiptFlowTests: XCTestCase {
    private func adMessage() throws -> [AnyHashable: Any] {
        let cases = try XCTUnwrap(PushVectors.load("payload-render")["cases"]).array
        return try userInfo(try XCTUnwrap(cases.first { $0["name"] == "ios advertising push" }?["message"]))
    }

    func testTapPostsOpenedOnTheBatchTimer() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let result = h.push.handleNotification(userInfo: try adMessage(), actionIdentifier: PushIdentifiers.defaultAction)
        XCTAssertEqual(result, .open(PushTap(kind: .link, target: "https://shop.example.com/sale")))
        await h.push.drain()
        XCTAssertEqual(h.transport.requests.count, 0, "receipts wait for the batch timer")
        XCTAssertEqual(h.scheduler.pendingDelays, [5])

        await h.fireTimers()
        let body = try XCTUnwrap(h.transport.bodies(PushClient.receiptsPath).first)
        XCTAssertNil(ReceiptBatch.validate(body))
        XCTAssertEqual(body["receipts"]?.array.first?["receipt_token"], "rt.v1.ad-token")
        XCTAssertEqual(body["receipts"]?.array.first?["event"], "opened")
        XCTAssertEqual(body["receipts"]?.array.first?["timestamp"], "2026-10-14T00:00:00.000Z")
        let observed1 = await h.push.state().queuedReceipts
        XCTAssertEqual(observed1, 0)
    }

    func testButtonAndUnsubscribeActions() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let message = try adMessage()
        XCTAssertEqual(
            h.push.handleNotification(userInfo: message, actionIdentifier: "msgmcp_btn_2"),
            .open(PushTap(kind: .deepLink, target: "shopapp://sale"))
        )
        XCTAssertEqual(h.push.handleNotification(userInfo: message, actionIdentifier: PushIdentifiers.unsubscribeAction), .consentScreen)
        XCTAssertEqual(h.push.handleNotification(userInfo: message, actionIdentifier: PushIdentifiers.dismissAction), .none)
        XCTAssertEqual(h.push.handleNotification(userInfo: ["aps": ["alert": "hi"]], actionIdentifier: PushIdentifiers.defaultAction), .notMsgmcp)
        await h.push.flush()
        let receipts = h.transport.bodies(PushClient.receiptsPath).flatMap { $0["receipts"]?.array ?? [] }
        XCTAssertEqual(receipts.count, 1, "only the button tap posts a receipt")
    }

    func testBatchesOfAtMostOneHundred() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let message = try adMessage()
        for _ in 0..<150 { h.push.handleNotification(userInfo: message, actionIdentifier: PushIdentifiers.defaultAction) }
        await h.push.flush()
        let sizes = h.transport.bodies(PushClient.receiptsPath).map { $0["receipts"]?.array.count ?? 0 }
        XCTAssertEqual(sizes, [100, 50])
    }

    func testRetryKeepsReceiptsAndFinalAnswersDropThem() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.receiptsPath, response(503), response(200, #"{"accepted":0,"duplicate":0,"rejected":[{"index":0,"code":"receipt_invalid"}]}"#))
        h.push.handleNotification(userInfo: try adMessage(), actionIdentifier: PushIdentifiers.defaultAction)
        await h.push.flush()
        let observed2 = await h.push.state().queuedReceipts
        XCTAssertEqual(observed2, 1)
        XCTAssertEqual(h.scheduler.pendingDelays.filter { $0 == 0.5 }, [0.5])

        await h.fireTimers()
        let observed3 = await h.push.state().queuedReceipts
        XCTAssertEqual(observed3, 0)
        XCTAssertTrue(h.diagnostics.all.contains(.receiptsRejected(count: 1)))
        XCTAssertEqual(h.transport.bodies(PushClient.receiptsPath).count, 2)
    }

    func testQueuedReceiptsSurviveRestart() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.receiptsPath, response(503))
        h.push.handleNotification(userInfo: try adMessage(), actionIdentifier: PushIdentifiers.defaultAction)
        await h.push.flush()
        let again = try h.restarted()
        await again.flush()
        XCTAssertEqual(h.transport.bodies(PushClient.receiptsPath).count, 2)
        let observed4 = await again.state().queuedReceipts
        XCTAssertEqual(observed4, 0)
    }

    func testExtensionPostsDeliveredAndParksFailures() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let poster = DeliveredReceiptPoster(
            client: PushClient(endpoint: URL(string: "https://api.messag.io")!, publishableKey: "pk_0123456789abcdef0123456789abcdef",
                               appIdHeader: "com.example.shop", transport: h.transport),
            inbox: h.inbox, clock: h.clock, uuid: SequentialUUID()
        )
        XCTAssertNil(poster.receipt(for: "bad token"))
        let first = try XCTUnwrap(poster.receipt(for: "rt.v1.ad-token"))
        let posted = await poster.post(first)
        XCTAssertTrue(posted)
        XCTAssertEqual(h.transport.bodies(PushClient.receiptsPath).first?["receipts"]?.array.first?["event"], "delivered")

        h.transport.enqueue(PushClient.receiptsPath, .failure(URLError(.timedOut)))
        let parked = await poster.post(try XCTUnwrap(poster.receipt(for: "rt.v1.info-token")))
        XCTAssertFalse(parked)

        // The app drains the inbox into its own queue on its next flush.
        await h.push.flush()
        let bodies = h.transport.bodies(PushClient.receiptsPath)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(bodies[2]["receipts"]?.array.first?["receipt_token"], "rt.v1.info-token")
        XCTAssertEqual(h.inbox.drain(), [])
    }
}

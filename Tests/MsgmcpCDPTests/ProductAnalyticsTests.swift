import XCTest
@testable import MsgmcpCDP

final class ProductAnalyticsTests: XCTestCase {
    func testDefaultsAndNoReplayBeforeConsent() async throws {
        let off = try Harness(consent: "granted")
        let h = try Harness(productAnalytics: true)
        defer { off.cleanUp(); h.cleanUp() }
        off.client.screenViewed("home")
        off.client.appOpened()
        off.client.track("manual")
        await off.client.flush()
        XCTAssertEqual(off.transport.batches.first?.compactMap { $0["event"]?.stringValue }, ["manual"])

        h.client.appOpened()
        h.client.screenViewed("before")
        h.client.elementClicked("early")
        h.client.setConsent(analytics: true)
        for key in ["", "123", "customer123456", "name@example.com", "/orders?id=17", "free text", "x\n", String(repeating: "a", count: 65)] {
            h.client.screenViewed(key)
            h.client.elementClicked(key)
        }
        h.client.appOpened()
        h.client.appOpened()
        h.client.screenViewed("checkout-step_1")
        h.client.screenViewed("checkout-step_1")
        h.client.elementClicked("checkout.pay")
        h.client.appBackgrounded()
        h.client.appBackgrounded()
        h.client.appOpened()
        h.client.screenViewed("checkout-step_1")
        await h.client.flush()
        let items = h.transport.batches.flatMap { $0 }.filter { $0["type"] == "track" }
        XCTAssertEqual(items.compactMap { $0["event"]?.stringValue }, [
            "session.started", "app.opened", "screen.viewed", "element.clicked", "app.backgrounded",
            "app.opened", "screen.viewed",
        ])
        XCTAssertEqual(items.first { $0["event"] == "screen.viewed" }?["properties"], ["screen_key": "checkout-step_1"])
        XCTAssertEqual(items.first { $0["event"] == "element.clicked" }?["properties"], ["element_key": "checkout.pay"])
    }

    func testSessionBoundaryAndIdentityReset() async throws {
        let h = try Harness(consent: "granted", productAnalytics: true)
        defer { h.cleanUp() }
        h.client.screenViewed("home")
        await h.client.drain()
        h.clock.advance(ms: 1_799_999)
        h.client.elementClicked("start")
        await h.client.drain()
        h.clock.advance(ms: 1_800_000)
        h.client.screenViewed("home")
        await h.client.flush()
        XCTAssertEqual(h.transport.batches.first?.compactMap { $0["event"]?.stringValue }, [
            "session.started", "screen.viewed", "element.clicked", "session.started", "screen.viewed",
        ])
        h.client.reset()
        h.client.screenViewed("home")
        await h.client.flush()
        XCTAssertEqual(h.transport.batches.last?.compactMap { $0["event"]?.stringValue }, ["session.started", "screen.viewed"])
        h.client.elementClicked("queued")
        h.client.setConsent(analytics: false)
        h.client.elementClicked("denied")
        h.client.setConsent(analytics: true)
        h.client.screenViewed("home")
        await h.client.flush()
        XCTAssertEqual(h.transport.batches.last?.compactMap { $0["event"]?.stringValue }, ["session.started", "screen.viewed"])
    }
}

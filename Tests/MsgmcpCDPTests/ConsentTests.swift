import XCTest
@testable import MsgmcpCDP

final class ConsentTests: XCTestCase {
    func testPendingConsentKeepsEventsInMemoryOnly() async throws {
        let h = try Harness()
        defer { h.cleanUp() }
        h.client.track("signup")
        await h.client.flush()
        XCTAssertTrue(h.transport.requests.isEmpty, "nothing is sent before consent")
        XCTAssertFalse(h.queueFileExists, "nothing is persisted before consent")
        XCTAssertTrue(h.scheduler.pending.isEmpty, "no flush timer runs before consent")
    }

    func testGrantingSendsPendingEventsAndRecordsTheGrant() async throws {
        let h = try Harness()
        defer { h.cleanUp() }
        h.client.track("signup")
        h.client.setConsent(analytics: true)
        await h.client.drain()
        XCTAssertTrue(h.queueFileExists, "granting persists the queue")
        XCTAssertEqual(h.defaults.string(forKey: CDPCore.consentKey), "granted")
        await h.client.flush()
        let items = try XCTUnwrap(h.transport.batches.first)
        XCTAssertEqual(items.map { $0["type"] }, ["track", "identify"])
        XCTAssertEqual(items[1]["consent"], ["analytics": "GRANTED"])
        XCTAssertEqual(h.scheduler.pending.map(\.delay), [5], "granting starts the 5 s flush timer")
    }

    func testMarketingOptOutSendsDeniedOnly() async throws {
        let h = try Harness()
        defer { h.cleanUp() }
        h.client.setConsent(analytics: true, marketingOptOut: true)
        await h.client.flush()
        XCTAssertEqual(h.transport.batches.first?.first?["consent"], ["analytics": "GRANTED", "marketing": "DENIED"])
    }

    func testDenyingClearsTheQueueAndStopsTracking() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.track("signup")
        await h.client.drain()
        XCTAssertTrue(h.queueFileExists)
        h.client.setConsent(analytics: false)
        h.client.track("after_deny")
        await h.client.flush()
        XCTAssertTrue(h.transport.requests.isEmpty)
        XCTAssertFalse(h.queueFileExists, "denying removes the persisted queue")
        XCTAssertEqual(h.defaults.string(forKey: CDPCore.consentKey), "denied")
        XCTAssertTrue(h.scheduler.pending.isEmpty, "denying cancels the flush timer")
    }

    func testStoredGrantIsHonouredOnLaunchWithoutResendingConsent() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.track("signup")
        await h.client.flush()
        XCTAssertEqual(h.transport.batches.first?.map { $0["event"] }, ["signup"])
    }
}

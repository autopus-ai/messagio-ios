import XCTest
@testable import MsgmcpCDP

final class BatchingTests: XCTestCase {
    func testTwentyQueuedEventsTriggerAFlush() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        for n in 0..<19 { h.client.track("event_\(n)") }
        await h.client.drain()
        XCTAssertTrue(h.transport.requests.isEmpty, "19 events stay queued")
        h.client.track("event_19")
        await h.client.drain()
        XCTAssertEqual(h.transport.batches.map(\.count), [20])
    }

    func testIntervalTimerFlushesAndReschedules() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.track("signup")
        await h.client.drain()
        XCTAssertTrue(h.transport.requests.isEmpty)
        h.scheduler.fire(delay: 5)
        await h.client.drain()
        XCTAssertEqual(h.transport.batches.map(\.count), [1])
        XCTAssertEqual(h.scheduler.pending.map(\.delay), [5], "the next tick is scheduled")
    }

    func testLargeQueueIsSplitWithinClientLimits() async throws {
        let h = try Harness(consent: "granted", flushAt: 1000)
        defer { h.cleanUp() }
        let filler = String(repeating: "x", count: 1000)
        for n in 0..<150 { h.client.track("event_\(n)", properties: ["note": .string(filler)]) }
        await h.client.flush()
        let counts = h.transport.batches.map(\.count)
        XCTAssertEqual(counts.reduce(0, +), 150)
        XCTAssertTrue(counts.allSatisfy { $0 <= 100 })
        XCTAssertGreaterThan(counts.count, 2, "1 KB items need the 64 KiB byte cap, not just the item cap")
        for request in h.transport.requests {
            XCTAssertLessThanOrEqual(request.httpBody?.count ?? .max, 65_536)
        }
        let sent = h.transport.batches.flatMap { $0 }.compactMap { $0["event"]?.stringValue }
        XCTAssertEqual(sent, (0..<150).map { "event_\($0)" }, "queue order is preserved across chunks")
    }

    func testTooOldItemsAreDroppedLocally() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.track("stale")
        await h.client.drain()
        h.clock.advance(ms: 2_592_000_001)
        h.client.track("fresh")
        await h.client.flush()
        XCTAssertEqual(h.transport.batches.flatMap { $0 }.map { $0["event"] }, ["fresh"])
        XCTAssertTrue(h.diagnostics.all.contains(.droppedTooOld(eventId: "00000000-0000-4000-8000-000000000002")))
    }

    func testInvalidEventIsDroppedAndPiiIsOnlyAWarning() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.track("Bad Name")
        h.client.track("signup", properties: ["user_phone": "redacted"])
        await h.client.flush()
        XCTAssertEqual(h.transport.batches.flatMap { $0 }.map { $0["event"] }, ["signup"])
        XCTAssertTrue(h.diagnostics.all.contains(.itemInvalid(eventId: "00000000-0000-4000-8000-000000000002", code: .invalidEventName)))
        XCTAssertTrue(h.diagnostics.all.contains(.piiHint(key: "user_phone")))
    }

    func testPrivacyBoundaryDuringFirstRequestStopsLaterBatches() async throws {
        enum Boundary: CaseIterable { case none, withdrawal, regrant, reset }
        for boundary in Boundary.allCases {
            let h = try Harness(consent: "granted", flushAt: 1000)
            defer { h.cleanUp() }
            let client = h.client
            for _ in 0..<131 { client.track("prior") }
            h.transport.interceptNextSend {
                switch boundary {
                case .none: break
                case .withdrawal: client.setConsent(analytics: false)
                case .regrant:
                    client.setConsent(analytics: false)
                    client.setConsent(analytics: true)
                case .reset: client.reset()
                }
            }
            await client.flush()
            await client.drain()
            let expected = boundary == .none ? [100, 31] : [100]
            XCTAssertEqual(h.transport.batches.map(\.count), expected, "\(boundary)")
            if boundary == .withdrawal { client.setConsent(analytics: true) }
            client.track("fresh")
            await client.flush()
            let events = h.transport.batches.flatMap { $0 }.compactMap { $0["event"]?.stringValue }
            XCTAssertEqual(events.filter { $0 == "prior" }.count, expected.reduce(0, +), "\(boundary)")
            XCTAssertEqual(events.last, "fresh")
        }
    }

    func testStaleRetryResponseIsNotScheduled() async throws {
        let h = try Harness(consent: "granted", flushAt: 1000)
        defer { h.cleanUp() }
        let client = h.client
        client.track("prior")
        h.transport.enqueue(jsonResponse(429, headers: ["Retry-After": "60"]))
        h.transport.interceptNextSend {
            client.setConsent(analytics: false)
            client.setConsent(analytics: true)
            client.track("fresh")
        }
        await client.flush()
        await client.drain()
        h.scheduler.fire(delay: 5)
        await client.drain()
        XCTAssertEqual(h.transport.batches.flatMap { $0 }.compactMap { $0["event"]?.stringValue }, ["prior", "fresh"])
        XCTAssertFalse(h.diagnostics.all.contains { if case .retryScheduled = $0 { return true }; return false })
    }
}

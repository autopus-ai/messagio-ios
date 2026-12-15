import XCTest
@testable import MsgmcpCDP

private struct BrokenUUID: UUIDGenerator {
    func next() -> String { "NOT-A-UUID" }
}

private struct UppercaseUUID: UUIDGenerator {
    func next() -> String { "0A0B0C0D-0000-4000-8000-0000000000AB" }
}

final class OutcomeTests: XCTestCase {
    private let day: Int64 = 86_400_000

    private func rejectedBody(_ codes: [String]) -> String {
        let entries = codes.enumerated().map { #"{"index":\#($0.offset),"code":"\#($0.element)"}"# }
        return #"{"accepted":0,"duplicate":0,"rejected":[\#(entries.joined(separator: ","))]}"#
    }

    func testQuietRejectionsAreDroppedAndReportedOncePerCode() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        let quiet = ["event_name_unregistered", "invalid_event_id", "dropped_consent", "too_old"]
        h.transport.enqueue(jsonResponse(200, rejectedBody(quiet)), jsonResponse(200, rejectedBody(["dropped_consent"])))
        for _ in quiet { h.client.track("page.view") }
        await h.client.flush()
        h.client.track("page.view")
        await h.client.flush()
        await h.client.flush()
        XCTAssertEqual(h.transport.requests.count, 2, "nothing is retried")
        let dropped = h.diagnostics.all.compactMap { entry -> String? in
            if case .serverDropped(let code) = entry { return code }
            return nil
        }
        XCTAssertEqual(dropped, quiet.sorted())
        XCTAssertFalse(h.diagnostics.all.contains { if case .itemsRejected = $0 { return true } else { return false } })
        XCTAssertFalse(h.diagnostics.all.contains { if case .retryScheduled = $0 { return true } else { return false } })
    }

    func testOtherRejectionsAreStillSurfaced() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.transport.enqueue(jsonResponse(200, rejectedBody(["dropped_consent", "event_id_conflict"])))
        h.client.track("a")
        h.client.track("b")
        await h.client.flush()
        XCTAssertTrue(h.diagnostics.all.contains(.itemsRejected([
            ServerRejection(eventId: "00000000-0000-4000-8000-000000000003", code: "event_id_conflict"),
        ])))
    }

    func testQuotaExceededBacksOffAndValidationFailedDrops() async throws {
        let h = try Harness(consent: "granted", random: 0)
        defer { h.cleanUp() }
        h.transport.enqueue(
            jsonResponse(429, #"{"error":{"code":"crm_quota_exceeded","message":"x"}}"#),
            jsonResponse(400, #"{"error":{"code":"validation_failed","message":"x"}}"#)
        )
        h.client.track("signup")
        await h.client.flush()
        XCTAssertTrue(h.diagnostics.all.contains(.retryScheduled(attempt: 1, delayMs: 500)))
        h.scheduler.fire(delay: 0.5)
        await h.client.drain()
        XCTAssertTrue(h.diagnostics.all.contains(.batchDropped(status: 400, code: "validation_failed", count: 1)))
        await h.client.flush()
        XCTAssertEqual(h.transport.requests.count, 2)
    }

    func testEventIdsAreLowercaseUUIDv4() async throws {
        for generator in [BrokenUUID(), UppercaseUUID()] as [UUIDGenerator] {
            let h = try Harness(consent: "granted", uuid: generator)
            defer { h.cleanUp() }
            h.client.track("page.view")
            await h.client.flush()
            let item = try XCTUnwrap(h.transport.batches.first?.first)
            let id = try XCTUnwrap(item["event_id"]?.stringValue)
            XCTAssertTrue(ItemRules.isValidAnonymousId(id), id)
            XCTAssertTrue(ItemRules.isValidAnonymousId(try XCTUnwrap(item["anonymous_id"]?.stringValue)))
        }
    }

    func testStaleRuleCoversTheRawAndCorrectedWindows() {
        let now: Int64 = 1_790_000_000_000
        XCTAssertFalse(ClockSkew.isStale(now: now, timestamp: now - 29 * day))
        XCTAssertTrue(ClockSkew.isStale(now: now, timestamp: now - 30 * day - 1))
        XCTAssertTrue(ClockSkew.isStale(now: now, timestamp: now - 34 * day - 1))
        XCTAssertEqual(ClockSkew.rawPastWindowMs, 34 * day)
    }
}

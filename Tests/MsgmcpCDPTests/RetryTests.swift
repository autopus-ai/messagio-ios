import XCTest
@testable import MsgmcpCDP

final class RetryTests: XCTestCase {
    func testBackoffDelayFollowsTheGuidance() {
        XCTAssertEqual(RetryPolicy.delayMs(attempt: 0, retryAfterSeconds: nil, random: 0), 500)
        XCTAssertEqual(RetryPolicy.delayMs(attempt: 0, retryAfterSeconds: nil, random: 0.5), 750)
        XCTAssertEqual(RetryPolicy.delayMs(attempt: 3, retryAfterSeconds: nil, random: 1), 8000)
        XCTAssertEqual(RetryPolicy.delayMs(attempt: 10, retryAfterSeconds: nil, random: 0), 30_000, "base caps at 60 s")
        XCTAssertEqual(RetryPolicy.delayMs(attempt: 0, retryAfterSeconds: 5, random: 0), 5000, "Retry-After raises the delay")
        XCTAssertEqual(RetryPolicy.delayMs(attempt: 0, retryAfterSeconds: 90, random: 0), 60_000, "still capped at 60 s")
        XCTAssertEqual(RetryPolicy.delayMs(attempt: 99, retryAfterSeconds: nil, random: 0.999), 59_970)
    }

    func testRetryableStatuses() {
        XCTAssertTrue(RetryPolicy.isRetryable(status: 429))
        XCTAssertTrue(RetryPolicy.isRetryable(status: 429, code: "crm_quota_exceeded"))
        XCTAssertFalse(RetryPolicy.isRetryable(status: 429, code: "profile_cap_reached"))
        XCTAssertTrue(RetryPolicy.isRetryable(status: 500))
        XCTAssertTrue(RetryPolicy.isRetryable(status: 599))
        for status in [400, 401, 403, 404, 413, 415] { XCTAssertFalse(RetryPolicy.isRetryable(status: status), "\(status)") }
    }

    func testServerErrorKeepsTheBatchAndBacksOff() async throws {
        let h = try Harness(consent: "granted", random: 0)
        defer { h.cleanUp() }
        h.transport.enqueue(jsonResponse(503, #"{"error":{"code":"crm_unavailable","message":"x"}}"#))
        h.client.track("signup")
        await h.client.flush()
        XCTAssertEqual(h.transport.requests.count, 1)
        XCTAssertTrue(h.diagnostics.all.contains(.retryScheduled(attempt: 1, delayMs: 500)))
        XCTAssertTrue(h.scheduler.pending.contains { $0.delay == 0.5 }, "retry fires after the backoff delay")

        h.scheduler.fire(delay: 5)
        await h.client.drain()
        XCTAssertEqual(h.transport.requests.count, 1, "the interval timer respects the backoff window")

        h.scheduler.fire(delay: 0.5)
        await h.client.drain()
        XCTAssertEqual(h.transport.batches.map { $0.map { $0["event"] } }, [["signup"], ["signup"]])
        await h.client.flush()
        XCTAssertEqual(h.transport.requests.count, 2, "the retried batch left the queue")
    }

    func testRetryAfterHeaderRaisesTheDelay() async throws {
        let h = try Harness(consent: "granted", random: 0)
        defer { h.cleanUp() }
        h.transport.enqueue(jsonResponse(429, #"{"error":{"code":"rate_limited","message":"x"}}"#, headers: ["retry-after": "7"]))
        h.client.track("signup")
        await h.client.flush()
        XCTAssertTrue(h.diagnostics.all.contains(.retryScheduled(attempt: 1, delayMs: 7000)))
    }

    func testNetworkFailureRetriesWithGrowingDelay() async throws {
        let h = try Harness(consent: "granted", random: 0)
        defer { h.cleanUp() }
        h.transport.enqueue(.failure(URLError(.notConnectedToInternet)), .failure(URLError(.timedOut)))
        h.client.track("signup")
        await h.client.flush()
        await h.client.flush()
        let delays = h.diagnostics.all.compactMap { entry -> Double? in
            if case .retryScheduled(_, let delay) = entry { return delay }
            return nil
        }
        XCTAssertEqual(delays, [500, 1000])
    }

    func testClientErrorDropsTheBatchWithoutRetry() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.transport.enqueue(jsonResponse(403, #"{"error":{"code":"app_id_not_allowed","message":"x"}}"#))
        h.client.track("signup")
        await h.client.flush()
        await h.client.flush()
        XCTAssertEqual(h.transport.requests.count, 1)
        XCTAssertTrue(h.diagnostics.all.contains(.batchDropped(status: 403, code: "app_id_not_allowed", count: 1)))
        XCTAssertFalse(h.scheduler.pending.contains { $0.delay != 5 }, "no retry is scheduled")
    }
}

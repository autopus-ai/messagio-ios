import Foundation
import XCTest
@testable import MsgmcpCDP

struct DeliveryOutcomeVectors: Decodable {
    struct Case: Decodable {
        let name: String
        let network_error: Bool
        let status: Int?
        let retry_after: String?
        let body: JSONValue?
        let outcome: String
    }
    let cases: [Case]
}

struct ResetVectors: Decodable {
    struct Expected: Decodable {
        let queued_after_reset: Int
        let queued_after_restart: Int
        let anonymous_id_rotated: Bool
        let identity_token_kept: Bool
        let consent_after_reset: String
    }
    struct Case: Decodable {
        let name: String
        let consent: String
        let identified: Bool
        let queued_before: Int
        let track_after_reset: Int
        let expected: Expected
    }
    let cases: [Case]
}

/// delivery-outcome and reset run against the whole client, so the answer parsing, the retry
/// rule and the persisted queue are covered together.
final class LifecycleVectorTests: XCTestCase {
    func testDeliveryOutcomeVectors() async throws {
        for c in try VectorLoader.load("delivery-outcome", as: DeliveryOutcomeVectors.self).cases {
            let h = try Harness(consent: "granted", flushAt: 100)
            defer { h.cleanUp() }
            if c.network_error {
                h.transport.enqueue(.failure(URLError(.notConnectedToInternet)))
            } else {
                let body = c.body.map { JSONWriter.data($0) } ?? Data()
                let headers = c.retry_after.map { ["Retry-After": $0] } ?? [:]
                h.transport.enqueue(.success(HTTPResponse(status: c.status ?? 0, headers: headers, body: body)))
            }
            h.client.track("signup")
            await h.client.flush()
            let state = await h.client.inspect()
            let dropped = h.diagnostics.all.contains { if case .batchDropped = $0 { return true } else { return false } }
            let retried = h.diagnostics.all.contains { if case .retryScheduled = $0 { return true } else { return false } }
            XCTAssertEqual(h.transport.requests.count, 1, c.name)
            XCTAssertEqual(state.queued, c.outcome == "retry" ? 1 : 0, "\(c.name): queued")
            XCTAssertEqual(dropped, c.outcome == "drop", "\(c.name): dropped")
            XCTAssertEqual(retried, c.outcome == "retry", "\(c.name): retry")
        }
    }

    func testResetVectors() async throws {
        let now = Timestamp.parse("2026-10-04T00:00:00.000Z")! / 1000
        for c in try VectorLoader.load("reset", as: ResetVectors.self).cases {
            let h = try Harness(consent: c.consent == "granted" ? "granted" : nil, flushAt: 1000)
            defer { h.cleanUp() }
            if c.identified {
                h.client.identify(userId: "user-1", token: makeToken(sub: "user-1", exp: now + 3600), traits: nil)
            }
            for _ in 0..<c.queued_before { h.client.track("page.view") }
            let before = await h.client.inspect()
            h.client.reset()
            for _ in 0..<c.track_after_reset { h.client.track("page.view") }
            let after = await h.client.inspect()
            XCTAssertEqual(after.queued, c.expected.queued_after_reset, "\(c.name): queued_after_reset")
            XCTAssertEqual(after.anonymousId != before.anonymousId, c.expected.anonymous_id_rotated, c.name)
            let storedToken = try h.tokens.readToken()
            XCTAssertEqual(after.hasToken || storedToken != nil, c.expected.identity_token_kept, c.name)
            XCTAssertEqual(after.consent, c.expected.consent_after_reset, c.name)
            let restarted = try h.restarted()
            let fresh = await restarted.inspect()
            XCTAssertEqual(fresh.queued, c.expected.queued_after_restart, "\(c.name): queued_after_restart")
        }
    }
}

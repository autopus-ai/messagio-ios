import XCTest
@testable import MsgmcpCDP

final class IdentityAndRequestTests: XCTestCase {
    private let now: Int64 = 1_791_072_000 // 2026-10-04T00:00:00Z, the harness clock

    func testRequestShapeMatchesTheContract() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.track("signup", properties: ["plan": "pro"])
        await h.client.flush()
        let request = try XCTUnwrap(h.transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.messag.io/v1/client/batch?k=pk_0123456789abcdef0123456789abcdef")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Msgmcp-App-Id"), "com.example.shop")
        let body = try XCTUnwrap(h.transport.bodies.first)
        XCTAssertEqual(Set(body.keys), ["batch", "sent_at"], "no identity_token without an identified item")
        XCTAssertEqual(body["sent_at"], "2026-10-04T00:00:00.000Z")
        let item = try XCTUnwrap(h.transport.batches.first?.first)
        XCTAssertEqual(Set(item.keys), ["type", "event_id", "event", "anonymous_id", "timestamp", "properties", "context"])
        XCTAssertEqual(item["event_id"], "00000000-0000-4000-8000-000000000002")
        XCTAssertEqual(item["anonymous_id"], "00000000-0000-4000-8000-000000000001")
        XCTAssertEqual(item["context"], [
            "library": ["name": "msgmcp-ios", "version": .string(DeviceContext.libraryVersion)],
            "app": ["version": "1.2.3", "build": "45"], "os": ["name": "iOS", "version": "17.0.0"],
            "locale": "ko-KR", "timezone": "Asia/Seoul",
        ])
        XCTAssertNil(ItemValidator.validate(.object(item), mode: .client, hasIdentityToken: false))
    }

    func testEndpointPathPrefixIsKept() async throws {
        let h = try Harness(consent: "granted", endpoint: "https://edge.example.com/ingest/")
        defer { h.cleanUp() }
        h.client.track("signup")
        await h.client.flush()
        XCTAssertEqual(h.transport.requests.first?.url?.path, "/ingest/v1/client/batch")
    }

    func testInvalidPublishableKeyIsRefused() {
        let config = CDPConfiguration(publishableKey: "pk_live_nothex")
        XCTAssertThrowsError(try MsgmcpCDP(configuration: config, dependencies: .live(storageSubdirectory: "unused")))
    }

    func testIdentifiedEventsCarryUserIdAndTheToken() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        let token = makeToken(sub: "user-42", exp: now + 3600)
        h.client.identify(userId: "user-42", token: token, traits: ["plan": "pro"])
        h.client.track("purchase")
        await h.client.flush()
        let body = try XCTUnwrap(h.transport.bodies.first)
        XCTAssertEqual(body["identity_token"], .string(token))
        let items = try XCTUnwrap(h.transport.batches.first)
        XCTAssertEqual(items.map { $0["user_id"] }, ["user-42", "user-42"])
        XCTAssertEqual(items[0]["traits"], ["plan": "pro"])
        XCTAssertEqual(try h.tokens.readToken(), token)
    }

    func testExpiringTokenStopsAttachingUserId() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.identify(userId: "user-42", token: makeToken(sub: "user-42", exp: now + 60), traits: nil)
        h.client.track("purchase")
        await h.client.drain()
        h.clock.advance(ms: 31_000) // 29 s left: no longer sendable
        await h.client.flush()
        let body = try XCTUnwrap(h.transport.bodies.first)
        XCTAssertNil(body["identity_token"])
        let items = try XCTUnwrap(h.transport.batches.first)
        XCTAssertEqual(items.map { $0["event"] }, ["purchase"], "the bare identify is dropped once stripped")
        XCTAssertNil(items[0]["user_id"])
        XCTAssertNotNil(items[0]["anonymous_id"])
    }

    func testMismatchedOrExpiredTokenIsRefusedAtIdentify() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.identify(userId: "user-42", token: makeToken(sub: "someone-else", exp: now + 3600), traits: nil)
        h.client.identify(userId: "user-42", token: makeToken(sub: "user-42", exp: now + 10), traits: nil)
        await h.client.flush()
        XCTAssertTrue(h.transport.requests.isEmpty)
        XCTAssertEqual(h.diagnostics.all, [.identityTokenSubjectMismatch, .identityTokenNotSendable])
    }

    func testRejectedTokenIsForgottenAndItemsRequeuedOnceWithoutIdentity() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        let rejected = jsonResponse(401, #"{"error":{"code":"identity_token_invalid","message":"x"}}"#)
        h.transport.enqueue(rejected, rejected)
        h.client.identify(userId: "user-42", token: makeToken(sub: "user-42", exp: now + 3600), traits: ["plan": "pro"])
        h.client.track("purchase")
        await h.client.flush()
        XCTAssertNil(try h.tokens.readToken())
        XCTAssertEqual(h.transport.requests.count, 2, "re-queued items are sent again right away")
        let retry = h.transport.batches[1]
        XCTAssertNil(h.transport.bodies[1]["identity_token"])
        XCTAssertEqual(retry.map { $0["type"] }, ["track"], "the identify has nothing left once user_id and traits go")
        XCTAssertNil(retry[0]["user_id"])
        await h.client.flush()
        XCTAssertEqual(h.transport.requests.count, 2, "a second rejection drops instead of looping")
    }

    func testResetStartsAFreshAnonymousIdentity() async throws {
        let h = try Harness(consent: "granted")
        defer { h.cleanUp() }
        h.client.identify(userId: "user-42", token: makeToken(sub: "user-42", exp: now + 3600), traits: nil)
        h.client.track("before")
        h.client.reset()
        h.client.track("after")
        await h.client.flush()
        let items = try XCTUnwrap(h.transport.batches.first)
        XCTAssertEqual(items.map { $0["event"] }, ["after"], "reset clears the queue")
        XCTAssertNil(items[0]["user_id"])
        XCTAssertNotEqual(items[0]["anonymous_id"], "00000000-0000-4000-8000-000000000001")
        XCTAssertEqual(h.defaults.string(forKey: CDPCore.anonymousIdKey), items[0]["anonymous_id"]?.stringValue)
        XCTAssertNil(try h.tokens.readToken())
    }
}

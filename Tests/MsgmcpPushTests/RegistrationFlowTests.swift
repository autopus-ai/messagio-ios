import Foundation
import XCTest
@testable import MsgmcpCDP
@testable import MsgmcpPush

final class RegistrationFlowTests: XCTestCase {
    private let tokenA = Data([0xa1, 0xb2, 0xc3, 0xd4])
    private let tokenB = Data([0xff, 0x00, 0x10, 0x20])

    func testFirstRegistrationRequestShape() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.push.setPermission(.provisional)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()

        let request = try XCTUnwrap(h.transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.messag.io/v1/client/push/devices?k=pk_0123456789abcdef0123456789abcdef")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Msgmcp-App-Id"), "com.example.shop")
        let body = try XCTUnwrap(h.transport.bodies(PushClient.devicesPath).first)
        XCTAssertNil(PushRegistrationValidator.validate(body))
        XCTAssertEqual(body["token"], "a1b2c3d4")
        XCTAssertEqual(body["permission"], "provisional")
        XCTAssertEqual(body["platform"], "ios")
        XCTAssertEqual(body["provider"], "apns")
        XCTAssertEqual(body["app_id"]?.string, PushHarness.appId)
        XCTAssertEqual(body["anonymous_id"], "3f2b8c1e-9d4a-4b7e-8c21-5a6f0e9d1b42")
        XCTAssertNil(body["previous_token"])
        XCTAssertEqual(body["context"]?["app_version"], "3.2.0")
        XCTAssertEqual(body["context"]?["sdk_version"]?.string, DeviceContext.libraryVersion)
        let state = await h.push.state()
        XCTAssertEqual(state.deviceId, FakeTransport.deviceId)
        XCTAssertEqual(state.subscribed, true)
    }

    func testUnchangedSkipsAndDailyRefreshAndRotation() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.push.setPermission(.granted)
        h.push.register(deviceToken: tokenA)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).count, 1)

        h.clock.advance(ms: 86_400_000)
        h.push.register(deviceToken: tokenA)
        h.push.register(deviceToken: tokenB)
        await h.push.drain()
        let bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertNil(bodies[1]["previous_token"])
        XCTAssertEqual(bodies[2]["token"], "ff001020")
        XCTAssertEqual(bodies[2]["previous_token"], "a1b2c3d4")
    }

    func testAcknowledgementSurvivesRestart() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.push.setPermission(.granted)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        XCTAssertNotNil(h.store.string(forKey: PushCore.registrationKey))
        let again = try h.restarted()
        again.setPermission(.granted)
        again.register(deviceToken: tokenA)
        await again.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).count, 1)
        let observed1 = await again.state().deviceId
        XCTAssertEqual(observed1, FakeTransport.deviceId)
    }

    func testIdentifyAndResetFollowLogoutSemantics() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let exp = h.clock.nowMilliseconds() / 1000 + 3600
        h.push.setPermission(.granted)
        h.push.register(deviceToken: tokenA)
        h.push.identify(userId: "user-42", token: makeToken(sub: "user-42", exp: exp))
        h.push.reset()
        await h.push.drain()

        XCTAssertEqual(h.identity.calls, ["identify:user-42", "reset"])
        let bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(bodies[1]["user_id"], "user-42")
        XCTAssertNotNil(bodies[1]["identity_token"])
        XCTAssertEqual(bodies[2]["reset"], true)
        XCTAssertNil(bodies[2]["user_id"])
        XCTAssertEqual(bodies[2]["anonymous_id"], "9a1d2c3b-4e5f-4a6b-9c7d-8e9f0a1b2c3d")
        bodies.forEach { XCTAssertNil(PushRegistrationValidator.validate($0)) }

        // A reset, once acknowledged, is not repeated.
        h.push.setPermission(.granted)
        await h.push.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).count, 3)
    }

    func testExpiredTokenNeverLogsTheDeviceOut() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let now = h.clock.nowMilliseconds() / 1000
        h.push.setPermission(.granted)
        h.push.identify(userId: "user-42", token: makeToken(sub: "user-42", exp: now + 120))
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        h.clock.advance(ms: 3_600_000)
        h.push.setPermission(.denied)
        await h.push.drain()
        let bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0]["user_id"], "user-42")
        XCTAssertNil(bodies[1]["user_id"])
        XCTAssertNil(bodies[1]["reset"])
    }

    func testRejectedIdentityTokenRegistersAnonymously() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.devicesPath, response(401, #"{"error":{"code":"identity_token_invalid","message":"x"}}"#))
        h.push.setPermission(.granted)
        h.push.identify(userId: "user-42", token: makeToken(sub: "user-42", exp: h.clock.nowMilliseconds() / 1000 + 3600))
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        let bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertNotNil(bodies[0]["user_id"])
        XCTAssertNil(bodies[1]["user_id"])
        XCTAssertNil(bodies[1]["identity_token"])
        XCTAssertTrue(h.diagnostics.all.contains(.identityTokenRejected))
    }

    func testServerErrorRetriesWithBackoff() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.devicesPath, response(503), .failure(URLError(.notConnectedToInternet)))
        h.push.setPermission(.granted)
        h.push.register(deviceToken: tokenA)
        await h.push.drain()
        XCTAssertEqual(h.scheduler.pendingDelays, [0.5])
        // A change during the backoff waits for the retry instead of sending at once.
        h.push.register(deviceToken: tokenB)
        await h.push.drain()
        XCTAssertEqual(h.transport.bodies(PushClient.devicesPath).count, 1)

        await h.fireTimers()
        XCTAssertEqual(h.scheduler.pendingDelays, [1.0])
        await h.fireTimers()
        let bodies = h.transport.bodies(PushClient.devicesPath)
        XCTAssertEqual(bodies.count, 3)
        XCTAssertEqual(bodies[2]["token"], "ff001020")
        XCTAssertNil(bodies[2]["previous_token"], "nothing was acknowledged yet")
        let observed2 = await h.push.state().deviceId
        XCTAssertEqual(observed2, FakeTransport.deviceId)
    }

    func testFinalErrorIsReportedNotRetried() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        h.transport.enqueue(PushClient.devicesPath, response(409, #"{"error":{"code":"device_limit","message":"x"}}"#))
        h.push.register(token: "sim-ok-device-1")
        await h.push.drain()
        XCTAssertEqual(h.scheduler.pendingDelays, [])
        XCTAssertTrue(h.diagnostics.all.contains(.registrationFailed(status: 409, code: "device_limit")))
    }

    func testInvalidConfigurationThrows() {
        let client = CDPConfiguration(publishableKey: "pk_0123456789abcdef0123456789abcdef", appId: nil)
        let deps = PushDependencies(
            transport: FakeTransport(), clock: ManualClock(), keyValueStore: InMemoryKeyValueStore(),
            tokenStore: InMemoryTokenStore(), receiptStorage: nil, inbox: nil, random: FixedRandom(),
            uuid: SequentialUUID(), scheduler: ManualScheduler()
        )
        XCTAssertThrowsError(try MsgmcpPush(
            configuration: PushConfiguration(pushAppId: "app_1", senderName: "x"), client: client,
            dependencies: deps, identity: StubIdentity()
        )) { XCTAssertEqual($0 as? PushConfigurationError, .invalidPushAppId) }
    }
}

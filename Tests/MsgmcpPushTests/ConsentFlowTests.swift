import Foundation
import XCTest
@testable import MsgmcpCDP
@testable import MsgmcpPush

final class ConsentFlowTests: XCTestCase {
    private func registered(_ h: PushHarness) async {
        h.push.setPermission(.granted)
        h.push.register(token: "sim-ok-device-1")
        await h.push.drain()
    }

    func testGrantSendsWordingProofAndReturnsNotice() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        await registered(h)
        let outcome = await h.push.setPushConsent(ad: true)
        XCTAssertEqual(outcome, .applied(notices: ["메시지오 / 2026-10-14 / 앱 푸시 광고 수신 동의 / 처리 완료"]))

        let body = try XCTUnwrap(h.transport.bodies(PushClient.batchPath).first)
        XCTAssertNil(body["identity_token"])
        let item = try XCTUnwrap(body["batch"]?.array.first)
        XCTAssertEqual(item["type"], "identify")
        XCTAssertEqual(item["consent"], ["push_ad": "GRANTED"])
        XCTAssertEqual(item["context"]?["push"], [
            "device_id": .string(FakeTransport.deviceId),
            "wording_hash": "a01ea37c794aadaa8b0f11c9cc89987a56be32d08b2170d7fcce37c62d5225ba",
            "screen_id": "msgmcp.consent.v1",
        ])
        XCTAssertNil(PushConsentValidator.validate(item, mode: .client, hasIdentityToken: false))
        let observed1 = await h.push.state().consent
        XCTAssertEqual(observed1, [.ad: true])
    }

    func testIdentifiedGrantCarriesIdentityToken() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let token = makeToken(sub: "user-42", exp: h.clock.nowMilliseconds() / 1000 + 3600)
        h.push.identify(userId: "user-42", token: token)
        await registered(h)
        _ = await h.push.setPushConsent(ad: true, night: true)
        let body = try XCTUnwrap(h.transport.bodies(PushClient.batchPath).first)
        XCTAssertEqual(body["identity_token"]?.string, token)
        XCTAssertEqual(body["batch"]?.array.first?["user_id"], "user-42")
    }

    func testUnsubscribeActionDenyCarriesActionId() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        await registered(h)
        let outcome = await h.push.setPushConsent(ad: false, fromUnsubscribeAction: true)
        XCTAssertEqual(outcome, .applied(notices: ["메시지오 / 2026-10-14 / 앱 푸시 광고 수신 거부 / 처리 완료"]))
        let item = try XCTUnwrap(h.transport.bodies(PushClient.batchPath).first?["batch"]?.array.first)
        XCTAssertEqual(item["context"]?["push"]?["action_id"], "msgmcp_unsubscribe")
    }

    func testConsentBeforeRegistrationIsQueuedThenSent() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let outcome = await h.push.setPushConsent(night: true, wording: "혜택 알림 동의")
        XCTAssertEqual(outcome, .queued)
        XCTAssertTrue(h.diagnostics.all.contains(.consentWordingWithoutAd(configured: "혜택 알림 동의")))
        XCTAssertEqual(h.transport.bodies(PushClient.batchPath).count, 0)

        await registered(h)
        let item = try XCTUnwrap(h.transport.bodies(PushClient.batchPath).first?["batch"]?.array.first)
        // A wording without 광고 is never recorded: the default wording's hash is sent instead.
        XCTAssertEqual(item["context"]?["push"]?["wording_hash"], "a01ea37c794aadaa8b0f11c9cc89987a56be32d08b2170d7fcce37c62d5225ba")
        let observed2 = await h.push.state().pendingConsents
        XCTAssertEqual(observed2, 0)
    }

    func testNetworkFailureQueuesAndRetries() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        await registered(h)
        h.transport.enqueue(PushClient.batchPath, response(503))
        let outcome = await h.push.setPushConsent(ad: false)
        XCTAssertEqual(outcome, .queued)
        await h.fireTimers()
        XCTAssertEqual(h.transport.bodies(PushClient.batchPath).count, 2)
        let observed3 = await h.push.state().consent
        XCTAssertEqual(observed3, [.ad: false])
    }

    func testServerRejectionIsFinal() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        await registered(h)
        h.transport.enqueue(PushClient.batchPath, response(200, #"{"accepted":0,"rejected":[{"index":0,"code":"context_invalid"}]}"#))
        let outcome = await h.push.setPushConsent(ad: true)
        XCTAssertEqual(outcome, .rejected(code: "context_invalid"))
        let observed4 = await h.push.state().pendingConsents
        XCTAssertEqual(observed4, 0)
        let observed5 = await h.push.state().consent
        XCTAssertEqual(observed5, [:])
    }

    func testLocalChecks() async throws {
        let h = try PushHarness()
        defer { h.cleanUp() }
        let observed6 = await h.push.setPushConsent()
        XCTAssertEqual(observed6, .rejected(code: "consent_invalid"))
        let observed7 = await h.push.setPushConsent(ad: true, screenId: "bad screen")
        XCTAssertEqual(observed7, .rejected(code: "context_invalid"))
    }

    @MainActor
    func testConsentModelShowsNoticeAndRevertsOnRejection() async throws {
        let h = try PushHarness(consentWording: "혜택 알림 동의")
        defer { h.cleanUp() }
        await registered(h)
        let model = MsgmcpConsentModel(push: h.push, origin: .unsubscribeAction)
        XCTAssertTrue(model.wordingWarning)
        XCTAssertEqual(model.adWording.effective, PushConsentWording.defaultWording)
        await model.load()
        XCTAssertFalse(model.adGranted)

        await model.setNight(true)
        XCTAssertFalse(model.nightGranted, "night consent needs ad consent first")
        await model.setAd(true)
        XCTAssertTrue(model.adGranted)
        XCTAssertEqual(model.notice, "메시지오 / 2026-10-14 / 앱 푸시 광고 수신 동의 / 처리 완료")
        let grant = try XCTUnwrap(h.transport.bodies(PushClient.batchPath).last?["batch"]?.array.first)
        XCTAssertNil(grant["context"]?["push"]?["action_id"], "a grant is never sent as an unsubscribe action")

        h.transport.enqueue(PushClient.batchPath, response(422, #"{"error":{"code":"validation_error","message":"x"}}"#))
        await model.setAd(false)
        XCTAssertTrue(model.adGranted, "a refused change is rolled back")
        XCTAssertEqual(model.errorMessage, MsgmcpConsentModel.failedMessage)
        let deny = try XCTUnwrap(h.transport.bodies(PushClient.batchPath).last?["batch"]?.array.first)
        XCTAssertEqual(deny["context"]?["push"]?["action_id"], "msgmcp_unsubscribe")
    }
}

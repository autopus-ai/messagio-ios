import Foundation
import XCTest
@testable import MsgmcpCDP
@testable import MsgmcpPush

/// Registration, rotation, consent and receipt vectors shared by every SDK.
final class ContractVectorTests: XCTestCase {
    func testRegistrationValidation() throws {
        let vectors = try PushVectors.load("registration")
        let cases = try XCTUnwrap(vectors["cases"]).array
        XCTAssertFalse(cases.isEmpty)
        for entry in cases {
            let name = entry["name"]?.string ?? "?"
            let request = try XCTUnwrap(entry["request"])
            XCTAssertEqual(PushRegistrationValidator.validate(request), entry["expected"]?.string, name)
            if let subscribed = entry["subscribed"]?.bool {
                let permission = try XCTUnwrap(request["permission"]?.string.flatMap(PushPermission.init(rawValue:)))
                XCTAssertEqual(permission.subscribes, subscribed, name)
            }
        }
    }

    func testTestEnrollmentValidation() throws {
        let vectors = try XCTUnwrap(PushVectors.load("registration")["test_enrollment"])
        let cases = try XCTUnwrap(vectors["cases"]).array
        XCTAssertFalse(cases.isEmpty)
        for entry in cases {
            let name = entry["name"]?.string ?? "?"
            let request = try XCTUnwrap(entry["request"])
            XCTAssertEqual(PushRegistrationValidator.validate(request), entry["expected"]?.string, name)
        }
        let codes = Set(try XCTUnwrap(vectors["redemption"]).array.compactMap { $0["code"]?.string })
        XCTAssertEqual(codes, PushCore.enrollmentRefusals)
    }

    func testIOSPermissionMapping() throws {
        let mapping = try XCTUnwrap(PushVectors.load("registration")["permission_mapping"]).array
        let ios = mapping.filter { $0["platform"] == "ios" }
        XCTAssertEqual(ios.count, 5)
        for entry in ios {
            let status = try XCTUnwrap(entry["os_value"]?.string)
            XCTAssertEqual(PushPermission(iosStatusName: status)?.rawValue, entry["permission"]?.string, status)
        }
    }

    func testTokenRotationPlan() throws {
        let vectors = try PushVectors.load("token-rotation")
        func snapshot(_ value: JSONValue) throws -> RegistrationSnapshot {
            RegistrationSnapshot(
                token: try XCTUnwrap(value["token"]?.string),
                permission: try XCTUnwrap(value["permission"]?.string.flatMap(PushPermission.init(rawValue:))),
                userId: value["user_id"]?.string, reset: value["reset"]?.bool ?? false,
                context: (value["context"]?.objectValue ?? [:]).compactMapValues(\.stringValue), anonymousId: nil
            )
        }
        for entry in try XCTUnwrap(vectors["sdk"]).array {
            let name = entry["name"]?.string ?? "?"
            var acknowledged: AcknowledgedRegistration?
            if let ack = entry["acknowledged"]?.nonNull, case .number(let at)? = ack["at_ms"] {
                acknowledged = AcknowledgedRegistration(snapshot: try snapshot(ack), atMs: Int64(at))
            }
            guard case .number(let now)? = entry["now_ms"] else { return XCTFail(name) }
            let decision = RegistrationPlan.decide(
                acknowledged: acknowledged, current: try snapshot(try XCTUnwrap(entry["current"])), nowMs: Int64(now)
            )
            XCTAssertEqual(decision.send, entry["expected"]?["send"]?.bool, name)
            XCTAssertEqual(decision.previousToken, entry["expected"]?["previous_token"]?.string, name)
        }
        for entry in try XCTUnwrap(vectors["rejected"]).array {
            let request = try XCTUnwrap(entry["request"])
            XCTAssertEqual(PushRegistrationValidator.validate(request), entry["expected"]?.string, entry["name"]?.string ?? "")
        }
    }

    func testConsentWordingHashAndWarning() throws {
        let vectors = try PushVectors.load("consent-wording")
        XCTAssertEqual(vectors["default_wording"]?.string, PushConsentWording.defaultWording)
        XCTAssertEqual(vectors["default_screen_id"]?.string, PushIdentifiers.defaultScreenId)
        for entry in try XCTUnwrap(vectors["wordings"]).array {
            let name = entry["name"]?.string ?? "?"
            let resolved = PushConsentWording.resolve(entry["configured"]?.string)
            XCTAssertEqual(resolved.effective, entry["effective"]?.string, name)
            XCTAssertEqual(resolved.hash, entry["wording_hash"]?.string, name)
            XCTAssertEqual(resolved.warning, entry["warning"]?.bool, name)
        }
    }

    func testResultNotices() throws {
        for entry in try XCTUnwrap(PushVectors.load("consent-wording")["notices"]).array {
            let kind = try XCTUnwrap(entry["kind"]?.string.flatMap(PushConsentKind.init(rawValue:)))
            let text = PushConsentNotice.text(
                sender: try XCTUnwrap(entry["sender"]?.string), date: try XCTUnwrap(entry["date"]?.string),
                kind: kind, granted: entry["value"] == "GRANTED"
            )
            XCTAssertEqual(text, entry["text"]?.string)
        }
        // 2026-10-14T15:00:00Z is already the 15th in Korea.
        XCTAssertEqual(PushConsentNotice.kstDate(Timestamp.parse("2026-10-14T15:00:00.000Z")!), "2026-10-15")
        XCTAssertEqual(PushConsentNotice.kstDate(Timestamp.parse("2026-10-14T14:59:59.999Z")!), "2026-10-14")
    }

    func testConsentItemValidation() throws {
        for entry in try XCTUnwrap(PushVectors.load("consent-wording")["items"]).array {
            let mode: ValidationMode = entry["mode"] == "secret" ? .secret : .client
            let code = PushConsentValidator.validate(
                try XCTUnwrap(entry["item"]), mode: mode, hasIdentityToken: entry["identity_token"]?.bool ?? false
            )
            XCTAssertEqual(code, entry["expected"]?.string, entry["name"]?.string ?? "")
        }
    }

    func testUnsubscribeActionConsentItem() throws {
        let consent = try XCTUnwrap(PushVectors.load("ad-action")["consent"])
        XCTAssertNil(PushConsentValidator.validate(try XCTUnwrap(consent["item"]), mode: .client, hasIdentityToken: false))
        // The SDK builds the same item for a DENY made on the screen the 수신거부 action opened.
        let pending = PendingConsent(
            id: "7c9e6679-7425-40de-944b-e07fc1f90ae7", values: ["push_ad": "DENIED"],
            wordingHash: PushConsentWording.resolve(nil).hash, screenId: PushIdentifiers.defaultScreenId,
            fromUnsubscribeAction: true, timestamp: "2026-10-14T00:00:00.000Z"
        )
        let built = pending.item(
            anonymousId: "3f2b8c1e-9d4a-4b7e-8c21-5a6f0e9d1b42", deviceId: "pdv_00000000000000000000000000000a01", userId: nil
        )
        XCTAssertEqual(built["context"]?["push"], consent["item"]?["context"]?["push"])
        XCTAssertEqual(built["consent"], consent["item"]?["consent"])
        XCTAssertNil(PushConsentValidator.validate(.object(built), mode: .client, hasIdentityToken: false))
        let notice = PushConsentNotice.text(sender: "메시지오", date: "2026-10-14", kind: .ad, granted: false)
        XCTAssertEqual(notice, consent["result_notice"]?.string)
    }

    func testReceiptBatchRequests() throws {
        for entry in try XCTUnwrap(PushVectors.load("receipt-batch")["requests"]).array {
            var body = entry["body"]
            if let repeated = entry["repeat"], case .number(let count)? = repeated["count"] {
                let receipt = try XCTUnwrap(repeated["receipt"])
                body = ["receipts": .array(Array(repeating: receipt, count: Int(count))), "sent_at": try XCTUnwrap(repeated["sent_at"])]
            }
            XCTAssertEqual(ReceiptBatch.validate(try XCTUnwrap(body)), entry["expected"]?.string, entry["name"]?.string ?? "")
        }
    }

    func testBuiltReceiptBodiesValidate() throws {
        let receipts = (0..<100).map {
            PushReceipt(id: "\($0)", receiptToken: "rt.v1.0001AbCdEfGhIjKlMnOp", event: .opened, timestamp: "2026-10-14T00:00:01.000Z")
        }
        XCTAssertNil(ReceiptBatch.validate(ReceiptBatch.body(receipts, sentAt: "2026-10-14T00:00:02.000Z")))
        XCTAssertFalse(PushReceipt.isValidToken("rt v1"))
        XCTAssertFalse(PushReceipt.isValidToken(""))
    }
}

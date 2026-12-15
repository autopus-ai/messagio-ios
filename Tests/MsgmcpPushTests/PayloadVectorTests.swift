import Foundation
import XCTest
@testable import MsgmcpCDP
@testable import MsgmcpPush

/// payload-render.json and ad-action.json, ios cases. Their golden cases carry
/// apps/api/internal/pushpayload/testdata/ios_*.json verbatim.
final class PayloadVectorTests: XCTestCase {
    private func expectation(_ payload: MsgmcpPushPayload) -> JSONValue {
        var data: [String: JSONValue] = [:]
        for (key, value) in payload.data { data[key] = .string(value) }
        return [
            "receipt_token": payload.receiptToken.map(JSONValue.string) ?? .null,
            "title": payload.title.map(JSONValue.string) ?? .null,
            "body": payload.body.map(JSONValue.string) ?? .null,
            "image": payload.image.map(JSONValue.string) ?? .null,
            "ad": .bool(payload.ad),
            "tap": ["kind": .string(payload.tap.kind.rawValue), "target": payload.tap.target.map(JSONValue.string) ?? .null],
            "actions": .array(payload.actions.map(Self.wire)),
            "data": .object(data),
        ]
    }

    static func wire(_ action: PushAction) -> JSONValue {
        [
            "id": .string(action.id), "label": .string(action.label), "opens": .string(action.opens.rawValue),
            "target": action.target.map(JSONValue.string) ?? .null,
            "receipt": action.receipt.map { .string($0.rawValue) } ?? .null,
        ]
    }

    func testRenderIOSCases() throws {
        let cases = try XCTUnwrap(PushVectors.load("payload-render")["cases"]).array.filter { $0["platform"] == "ios" }
        XCTAssertEqual(cases.count, 3)
        for entry in cases {
            let name = entry["name"]?.string ?? "?"
            let message = try XCTUnwrap(entry["message"])
            let parsed = MsgmcpPushPayload.parse(message)
            guard let expected = entry["expected"]?.nonNull else {
                XCTAssertNil(parsed, name)
                continue
            }
            XCTAssertEqual(try expectation(XCTUnwrap(parsed, name)), expected, name)
            // The same message as a Foundation userInfo dictionary renders identically.
            XCTAssertEqual(MsgmcpPushPayload.parse(userInfo: try userInfo(message)), parsed, name)
        }
    }

    func testAdActionIOSCases() throws {
        let vectors = try PushVectors.load("ad-action")
        XCTAssertEqual(vectors["unsubscribe_action"]?["id"]?.string, PushIdentifiers.unsubscribeAction)
        XCTAssertEqual(vectors["unsubscribe_action"]?["label"]?.string, PushIdentifiers.unsubscribeLabel)
        XCTAssertEqual(vectors["unsubscribe_action"]?["ios_category"]?.string, MsgmcpAdCategory.identifier)
        let cases = try XCTUnwrap(vectors["cases"]).array.filter { $0["platform"] == "ios" }
        XCTAssertEqual(cases.count, 2)
        for entry in cases {
            let payload = try XCTUnwrap(MsgmcpPushPayload.parse(try XCTUnwrap(entry["message"])))
            XCTAssertEqual(.array(payload.actions.map(Self.wire)), entry["expected_actions"], entry["name"]?.string ?? "")
        }
    }

    func testCategoryPlan() throws {
        let render = try XCTUnwrap(PushVectors.load("payload-render")["cases"]).array
        func payload(_ name: String) throws -> MsgmcpPushPayload {
            let entry = try XCTUnwrap(render.first { $0["name"]?.string == name })
            return try XCTUnwrap(MsgmcpPushPayload.parse(try XCTUnwrap(entry["message"])))
        }
        XCTAssertNil(MsgmcpAdCategory.categoryIdentifier(for: try payload("ios information push")))
        let ad = try XCTUnwrap(MsgmcpAdCategory.categoryIdentifier(for: try payload("ios advertising push")))
        XCTAssertTrue(ad.hasPrefix("MSGMCP_BTN_"))
        XCTAssertEqual(ad.count, "MSGMCP_BTN_".count + 16)
        let bare = try XCTUnwrap(MsgmcpPushPayload.parse(["aps": ["alert": ["title": "t", "body": "b"]], "msgmcp": ["v": 1, "ad": true]]))
        XCTAssertEqual(MsgmcpAdCategory.categoryIdentifier(for: bare), "MSGMCP_AD")
    }

    func testTapTargets() throws {
        let render = try XCTUnwrap(PushVectors.load("payload-render")["cases"]).array
        let ad = try XCTUnwrap(render.first { $0["name"] == "ios advertising push" }?["message"])
        let payload = try XCTUnwrap(MsgmcpPushPayload.parse(ad))
        XCTAssertEqual(payload.open(actionIdentifier: PushIdentifiers.defaultAction)?.target, "https://shop.example.com/sale")
        XCTAssertEqual(payload.open(actionIdentifier: "msgmcp_btn_2")?.opens, .deepLink)
        XCTAssertNil(payload.open(actionIdentifier: PushIdentifiers.dismissAction))
        XCTAssertEqual(payload.imageURL, URL(string: "https://cdn.example.com/push/fall.png"))
        let plainImage = MsgmcpPushPayload.parse(["aps": [:], "msgmcp": ["v": 1, "image": "http://x.example/a.png"]])
        XCTAssertNil(plainImage?.imageURL)
    }
}

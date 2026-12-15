import XCTest
@testable import MsgmcpCDP

final class ValidationVectorTests: XCTestCase {
    func testEventNameVectors() throws {
        let doc = try VectorLoader.load("event-name", as: EventNameVectors.self)
        XCTAssertFalse(doc.cases.isEmpty)
        for c in doc.cases {
            XCTAssertEqual(ItemRules.isValidEventName(c.name), c.valid, "event name \(c.name.debugDescription)")
        }
    }

    func testBatchPayloadCasesFollowPrecedence() throws {
        let doc = try VectorLoader.load("batch-payload", as: BatchPayloadVectors.self)
        XCTAssertFalse(doc.cases.isEmpty)
        for c in doc.cases {
            let mode: ValidationMode = c.mode == "client" ? .client : .secret
            let code = ItemValidator.validate(c.item, mode: mode, hasIdentityToken: c.identity_token)
            XCTAssertEqual(code?.rawValue, c.expected, c.name)
        }
    }

    func testPiiHints() throws {
        let doc = try VectorLoader.load("batch-payload", as: BatchPayloadVectors.self)
        for h in doc.pii_hints {
            XCTAssertEqual(ItemRules.piiHint(h.key), h.hint, h.key)
        }
    }

    func testExampleBatchesAreValidAndWithinTheClientCap() throws {
        let doc = try VectorLoader.load("batch-payload", as: BatchPayloadVectors.self)
        guard case .object(let client) = doc.examples.client_batch, case .array(let items)? = client["batch"] else {
            return XCTFail("client_batch example must be an object with a batch array")
        }
        for item in items {
            XCTAssertNil(ItemValidator.validate(item, mode: .client, hasIdentityToken: false))
        }
        for item in doc.examples.secret_batch.batch {
            XCTAssertNil(ItemValidator.validate(item, mode: .secret, hasIdentityToken: false))
        }
        XCTAssertLessThanOrEqual(JSONWriter.byteCount(doc.examples.client_batch), 65536)
    }

    func testCompactWriterMatchesJavaScriptStringify() {
        let value: JSONValue = ["b": [1, 1.5, true, .null], "a": "q\"\\\n\u{01}/é"]
        XCTAssertEqual(JSONWriter.string(value), #"{"a":"q\"\\\n\u0001/é","b":[1,1.5,true,null]}"#)
        XCTAssertEqual(JSONWriter.string(.number(1e21)), "1e+21")
        XCTAssertEqual(JSONWriter.string(.number(1e-7)), "1e-7")
        XCTAssertEqual(JSONWriter.string(.number(0.000001)), "0.000001")
        XCTAssertEqual(JSONWriter.string(.number(123.456)), "123.456")
        XCTAssertEqual(JSONWriter.string(.number(-0.0)), "0")
        XCTAssertEqual(JSONWriter.string(.number(1.5e300)), "1.5e+300")
        XCTAssertEqual(JSONWriter.string(.number(1790086400)), "1790086400")
    }
}

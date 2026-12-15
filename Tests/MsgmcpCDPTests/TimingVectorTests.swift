import CryptoKit
import XCTest
@testable import MsgmcpCDP

final class TimingVectorTests: XCTestCase {
    func testClockSkewVectors() throws {
        let doc = try VectorLoader.load("clock-skew", as: ClockSkewVectors.self)
        XCTAssertFalse(doc.cases.isEmpty)
        for c in doc.cases {
            let received = try XCTUnwrap(Timestamp.parse(c.received_at), c.name)
            let occurred = try XCTUnwrap(Timestamp.parse(c.timestamp), c.name)
            let sent = try c.sent_at.map { try XCTUnwrap(Timestamp.parse($0), c.name) }
            let result = ClockSkew.adjust(receivedAt: received, sentAt: sent, timestamp: occurred)
            XCTAssertEqual(result.outcome.rawValue, c.outcome, c.name)
            XCTAssertEqual(result.timestamp.map(Timestamp.format), c.expected_timestamp, c.name)
            XCTAssertEqual(result.clockAdjusted, c.clock_adjusted, c.name)
        }
    }

    func testTimestampParsingFollowsDateParse() {
        // V8 rolls an out-of-month day over and accepts 24:00:00 exactly; mirror that.
        XCTAssertEqual(Timestamp.parse("2026-02-30T00:00:00Z"), 1_772_409_600_000)
        XCTAssertEqual(Timestamp.parse("2026-10-04T24:00:00Z"), 1_791_158_400_000)
        XCTAssertEqual(Timestamp.parse("2026-10-04T00:00:00.5Z"), 1_791_072_000_500)
        XCTAssertNil(Timestamp.parse("2026-10-04T24:00:00.001Z"))
        XCTAssertNil(Timestamp.parse("2026-10-04T23:59:60Z"))
        XCTAssertNil(Timestamp.parse("2026-13-01T00:00:00Z"))
        XCTAssertNil(Timestamp.parse("2026-10-32T00:00:00Z"))
        XCTAssertNil(Timestamp.parse("2026-10-04T00:00:00Z\n"))
    }

    func testSplitVectors() throws {
        let doc = try VectorLoader.load("split", as: SplitVectors.self)
        XCTAssertFalse(doc.cases.isEmpty)
        for c in doc.cases {
            let result = BatchSplitter.split(
                sizes: c.sizes, maxItems: c.limits.max_items, maxBytes: c.limits.max_bytes, overhead: c.limits.overhead
            )
            XCTAssertEqual(result.chunks, c.expected.chunks, c.name)
            XCTAssertEqual(result.oversize, c.expected.oversize, c.name)
        }
    }

    func testIdentityTokenClientSendableVectors() throws {
        let doc = try VectorLoader.load("identity-token", as: IdentityTokenVectors.self)
        XCTAssertFalse(doc.client_sendable.isEmpty)
        for c in doc.client_sendable {
            let result = IdentityToken.inspect(c.token, now: c.now)
            XCTAssertEqual(result.sendable, c.sendable, c.name)
            XCTAssertEqual(result.sub, c.sub, c.name)
            XCTAssertEqual(result.exp, c.exp, c.name)
        }
    }

    // The SDK never holds a signing secret; this only proves the vendored tokens are genuine
    // HS256 signatures so the inspection vectors exercise real server-issued shapes.
    func testIdentityTokenSignVectorsCarryValidSignatures() throws {
        let doc = try VectorLoader.load("identity-token", as: IdentityTokenVectors.self)
        XCTAssertFalse(doc.sign.isEmpty)
        for c in doc.sign {
            let parts = c.token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            XCTAssertEqual(parts.count, 3, c.name)
            let secret = try XCTUnwrap(doc.secrets[c.secret_kid], c.name)
            let key = SymmetricKey(data: Data(secret.utf8))
            let mac = HMAC<SHA256>.authenticationCode(for: Data("\(parts[0]).\(parts[1])".utf8), using: key)
            XCTAssertEqual(Base64URL.encode(Data(mac)), parts[2], c.name)
            let claims = IdentityToken.inspect(c.token, now: c.claims.iat)
            XCTAssertEqual(claims.sub, c.claims.sub, c.name)
            XCTAssertEqual(claims.exp, c.claims.exp, c.name)
            let header = try XCTUnwrap(Base64URL.decode(parts[0]).flatMap { try? JSONValue.parse($0) }, c.name)
            XCTAssertEqual(header, ["alg": "HS256", "kid": .string(c.kid)], c.name)
        }
    }
}

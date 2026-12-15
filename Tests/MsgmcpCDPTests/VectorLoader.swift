import Foundation
import XCTest
@testable import MsgmcpCDP

// The vector files are vendored byte-for-byte from contracts/v1/crm-vectors, so every test
// reads them through the bundle instead of copying expectations into Swift literals.
enum VectorLoader {
    static func data(_ name: String) throws -> Data {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Vectors"),
            "missing vector file \(name).json"
        )
        return try Data(contentsOf: url)
    }

    static func load<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: data(name))
    }
}

struct EventNameVectors: Decodable {
    struct Case: Decodable { let name: String; let valid: Bool }
    let cases: [Case]
}

struct BatchPayloadVectors: Decodable {
    struct Case: Decodable {
        let name: String
        let mode: String
        let identity_token: Bool
        let item: JSONValue
        let expected: String?
    }
    struct PiiHint: Decodable { let key: String; let hint: Bool }
    struct Envelope: Decodable { let batch: [JSONValue]; let sent_at: String }
    struct Examples: Decodable { let client_batch: JSONValue; let secret_batch: Envelope }
    let cases: [Case]
    let pii_hints: [PiiHint]
    let examples: Examples
}

struct ClockSkewVectors: Decodable {
    struct Case: Decodable {
        let name: String
        let received_at: String
        let sent_at: String?
        let timestamp: String
        let outcome: String
        let expected_timestamp: String?
        let clock_adjusted: Bool
    }
    let cases: [Case]
}

struct SplitVectors: Decodable {
    struct Limits: Decodable { let max_items: Int; let max_bytes: Int; let overhead: Int }
    struct Expected: Decodable { let chunks: [[Int]]; let oversize: [Int] }
    struct Case: Decodable { let name: String; let sizes: [Int]; let limits: Limits; let expected: Expected }
    let cases: [Case]
}

struct IdentityTokenVectors: Decodable {
    struct Claims: Decodable { let wid: String; let sub: String; let iat: Int64; let exp: Int64 }
    struct Sign: Decodable { let name: String; let kid: String; let secret_kid: String; let claims: Claims; let token: String }
    struct Sendable: Decodable { let name: String; let token: String; let now: Int64; let sendable: Bool; let sub: String?; let exp: Int64? }
    let secrets: [String: String]
    let sign: [Sign]
    let client_sendable: [Sendable]
}

import Foundation

/// SDK-side identity token inspection (port of inspectIdentityToken). The SDK holds no secret,
/// so it checks only shape, alg and remaining lifetime; the server does the real verification.
public enum IdentityToken {
    public struct Inspection: Equatable, Sendable {
        public let sendable: Bool
        public let sub: String?
        public let exp: Int64?
    }

    /// user_id is attached only while the token has more than this many seconds left.
    static let sendableMarginSeconds: Int64 = 30

    public static func inspect(_ token: String, now: Int64) -> Inspection {
        let refused = Inspection(sendable: false, sub: nil, exp: nil)
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let header = decode(parts[0]), let claims = decode(parts[1]),
              header["alg"] == "HS256", parts[2].utf8.count == 43, Base64URL.isAlphabet(parts[2]) else { return refused }
        guard let sub = claims["sub"]?.stringValue, case .number(let rawExp)? = claims["exp"],
              let exp = integral(rawExp) else { return refused }
        return Inspection(sendable: exp > now + sendableMarginSeconds, sub: sub, exp: exp)
    }

    private static func decode(_ part: String) -> [String: JSONValue]? {
        guard !part.isEmpty, Base64URL.isAlphabet(part), let data = Base64URL.decode(part) else { return nil }
        return (try? JSONValue.parse(data))?.objectValue
    }

    // Number.isInteger semantics: 1790086400.0 counts, 1.5 and out-of-range values do not.
    private static func integral(_ value: Double) -> Int64? {
        guard value.isFinite, value.rounded() == value, abs(value) <= 9_007_199_254_740_992 else { return nil }
        return Int64(value)
    }
}

enum Base64URL {
    static func isAlphabet(_ text: String) -> Bool {
        text.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func decode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }

    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

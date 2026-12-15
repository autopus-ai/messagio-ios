import Foundation

/// Field-level patterns from the contract's x-limits. They are hand-written rather than
/// NSRegularExpression because ICU's `$` also matches before a trailing newline, which would
/// accept "signup\n" where the JavaScript reference rejects it.
public enum ItemRules {
    private static let lower = UInt8(ascii: "a")...UInt8(ascii: "z")
    private static let upper = UInt8(ascii: "A")...UInt8(ascii: "Z")
    private static let digit = UInt8(ascii: "0")...UInt8(ascii: "9")
    private static let hex: Set<UInt8> = Set(Array("0123456789abcdef".utf8))
    private static let piiWords: Set<Substring> = [
        "phone", "mobile", "tel", "email", "mail", "rrn", "jumin", "ssn", "card", "password", "passwd",
    ]

    /// ^[a-z][a-z0-9_.:]{0,63}$ with no run of six or more digits.
    public static func isValidEventName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard let first = bytes.first, lower.contains(first), bytes.count <= 64 else { return false }
        var run = 0
        for byte in bytes {
            guard lower.contains(byte) || digit.contains(byte) || ":_.".utf8.contains(byte) else { return false }
            run = digit.contains(byte) ? run + 1 : 0
            if run >= 6 { return false }
        }
        return true
    }

    /// Case-insensitive match of pii_hint_pattern: a sensitive word bounded by separators or ends.
    public static func piiHint(_ key: String) -> Bool {
        let folded = String(key.unicodeScalars.map { scalar -> Character in
            ("A"..."Z").contains(scalar) ? Character(Unicode.Scalar(scalar.value + 32)!) : Character(scalar)
        })
        return folded.split(omittingEmptySubsequences: false, whereSeparator: { "_.:-".contains($0) })
            .contains { piiWords.contains($0) }
    }

    /// ^[!-~]{1,128}$
    static func isValidEventId(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        return (1...128).contains(bytes.count) && bytes.allSatisfy { (0x21...0x7E).contains($0) }
    }

    /// Lowercase canonical UUIDv4.
    package static func isValidAnonymousId(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard bytes.count == 36 else { return false }
        for (index, byte) in bytes.enumerated() {
            switch index {
            case 8, 13, 18, 23: if byte != UInt8(ascii: "-") { return false }
            case 14: if byte != UInt8(ascii: "4") { return false }
            case 19: if !"89ab".utf8.contains(byte) { return false }
            default: if !hex.contains(byte) { return false }
            }
        }
        return true
    }

    /// 1-128 code points, none of them C0 controls or DEL.
    package static func isValidUserId(_ id: String) -> Bool {
        let scalars = id.unicodeScalars
        return (1...128).contains(scalars.count) && scalars.allSatisfy { $0.value > 0x1F && $0.value != 0x7F }
    }

    /// ^[A-Za-z0-9_.:-]{1,64}$
    static func isValidPropertyKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        return (1...64).contains(bytes.count) && bytes.allSatisfy {
            lower.contains($0) || upper.contains($0) || digit.contains($0) || "_.:-".utf8.contains($0)
        }
    }

    /// ^[a-z][a-z0-9_]{0,39}$
    static func isValidTraitKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        guard let first = bytes.first, lower.contains(first), bytes.count <= 40 else { return false }
        return bytes.allSatisfy { lower.contains($0) || digit.contains($0) || $0 == UInt8(ascii: "_") }
    }

    /// The reference counts characters as code points (`[...value].length`).
    package static func chars(_ text: String) -> Int {
        text.unicodeScalars.count
    }
}

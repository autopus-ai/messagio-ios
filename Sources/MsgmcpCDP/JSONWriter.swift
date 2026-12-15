import Foundation

/// Compact JSON serialisation that reproduces JavaScript's JSON.stringify output length.
/// Every byte limit in the contract is defined as the UTF-8 length of compact JSON, so the
/// SDK writes its own bodies instead of trusting JSONSerialization's escaping choices
/// (for example its escaping of "/" or its number formatting).
package enum JSONWriter {
    package static func string(_ value: JSONValue) -> String {
        var out = ""
        write(value, into: &out)
        return out
    }

    package static func data(_ value: JSONValue) -> Data {
        Data(string(value).utf8)
    }

    package static func byteCount(_ value: JSONValue) -> Int {
        string(value).utf8.count
    }

    private static func write(_ value: JSONValue, into out: inout String) {
        switch value {
        case .string(let text): writeString(text, into: &out)
        case .number(let number): out += formatNumber(number)
        case .bool(let flag): out += flag ? "true" : "false"
        case .null: out += "null"
        case .array(let items):
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                write(item, into: &out)
            }
            out += "]"
        case .object(let members):
            // Sorted keys keep request bodies deterministic; order never changes the length.
            out += "{"
            for (index, key) in members.keys.sorted().enumerated() {
                if index > 0 { out += "," }
                writeString(key, into: &out)
                out += ":"
                write(members[key]!, into: &out)
            }
            out += "}"
        }
    }

    private static func writeString(_ text: String, into out: inout String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }

    /// Formats a double the way ECMAScript Number::toString does. Swift's description already
    /// yields the shortest round-trip digits; only the placement of the decimal point differs.
    static func formatNumber(_ number: Double) -> String {
        guard number.isFinite else { return "null" }
        if number == 0 { return "0" }
        let sign = number < 0 ? "-" : ""
        let text = "\(abs(number))"
        let parts = text.split(separator: "e", maxSplits: 1).map(String.init)
        let exponent = parts.count == 2 ? Int(parts[1].replacingOccurrences(of: "+", with: ""))! : 0
        let mantissa = parts[0].split(separator: ".", maxSplits: 1).map(String.init)
        var digits = Array(mantissa[0] + (mantissa.count == 2 ? mantissa[1] : ""))
        var point = mantissa[0].count + exponent
        while digits.first == "0" { digits.removeFirst(); point -= 1 }
        while digits.last == "0" { digits.removeLast() }
        let k = digits.count, n = point
        let all = String(digits)
        if k <= n && n <= 21 { return sign + all + String(repeating: "0", count: n - k) }
        if 0 < n && n <= 21 { return sign + String(digits[..<n]) + "." + String(digits[n...]) }
        if -6 < n && n <= 0 { return sign + "0." + String(repeating: "0", count: -n) + all }
        let e = n - 1
        let head = k == 1 ? all : String(digits[0]) + "." + String(digits[1...])
        return sign + head + "e" + (e < 0 ? "-" : "+") + String(abs(e))
    }
}

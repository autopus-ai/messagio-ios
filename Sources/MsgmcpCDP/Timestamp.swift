import Foundation

/// RFC 3339 UTC timestamps as milliseconds since the Unix epoch. Parsing mirrors the
/// reference's `pattern + Date.parse` pair: V8 accepts day 29-31 in any month (rolling over)
/// and 24:00:00 exactly, and rejects any other out-of-range field.
package enum Timestamp {
    package static func parse(_ text: String) -> Int64? {
        let b = Array(text.utf8)
        guard b.count == 20 || (22...24).contains(b.count), b.last == UInt8(ascii: "Z") else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int? {
            var value = 0
            for index in start..<(start + count) {
                guard (48...57).contains(b[index]) else { return nil }
                value = value * 10 + Int(b[index] - 48)
            }
            return value
        }
        let separators: [(Int, Character)] = [(4, "-"), (7, "-"), (10, "T"), (13, ":"), (16, ":")]
        guard separators.allSatisfy({ b[$0.0] == $0.1.asciiValue }),
              let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
              let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2) else { return nil }
        var millis = 0
        if b.count > 20 {
            let fraction = b.count - 21
            guard b[19] == UInt8(ascii: "."), let value = digits(20, fraction) else { return nil }
            millis = value * [100, 10, 1][fraction - 1]
        }
        guard (1...12).contains(month), (1...31).contains(day), minute < 60, second < 60 else { return nil }
        guard hour < 24 || (hour == 24 && minute == 0 && second == 0 && millis == 0) else { return nil }
        let days = daysFromCivil(year: year, month: month, day: 1) + Int64(day - 1)
        let seconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second)
        return seconds * 1000 + Int64(millis)
    }

    /// Formats like JavaScript's toISOString: always three fractional digits and a Z suffix.
    package static func format(_ millis: Int64) -> String {
        let days = Int64((Double(millis) / 86_400_000).rounded(.down))
        let remainder = millis - days * 86_400_000
        let (year, month, day) = civilFromDays(days)
        let ms = Int(remainder % 1000), totalSeconds = Int(remainder / 1000)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
            year, month, day, totalSeconds / 3600, (totalSeconds / 60) % 60, totalSeconds % 60, ms
        )
    }

    static func format(_ date: Date) -> String {
        format(Int64((date.timeIntervalSince1970 * 1000).rounded(.down)))
    }

    // Howard Hinnant's days_from_civil / civil_from_days for the proleptic Gregorian calendar.
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = Int64((month + 9) % 12)
        let doy = (153 * mp + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civilFromDays(_ days: Int64) -> (Int, Int, Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        return (Int(year), Int(month), Int(day))
    }
}

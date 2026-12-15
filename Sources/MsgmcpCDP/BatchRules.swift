import Foundation

/// Port of adjustClock: the server's skew correction and time window for one item timestamp.
/// The SDK runs it with received_at = now to drop queued items the server could only reject.
enum ClockSkew {
    enum Outcome: String { case accepted, clamped, tooOld = "too_old" }

    struct Result: Equatable {
        let outcome: Outcome
        let timestamp: Int64?
        let clockAdjusted: Bool
    }

    static let thresholdMs: Int64 = 60_000
    static let pastWindowMs: Int64 = 2_592_000_000
    static let futureWindowMs: Int64 = 600_000

    static func adjust(receivedAt received: Int64, sentAt sent: Int64?, timestamp: Int64) -> Result {
        var occurred = timestamp
        var adjusted = false
        if let sent, abs(received - sent) > thresholdMs {
            occurred += received - sent
            adjusted = true
        }
        if occurred < received - pastWindowMs { return Result(outcome: .tooOld, timestamp: nil, clockAdjusted: adjusted) }
        if occurred > received + futureWindowMs { return Result(outcome: .clamped, timestamp: received, clockAdjusted: true) }
        return Result(outcome: .accepted, timestamp: occurred, clockAdjusted: adjusted)
    }

    /// The server rejects a raw timestamp older than 34 days whatever sent_at says.
    static let rawPastWindowMs: Int64 = 2_937_600_000

    /// The local drop rule: the raw 34-day bound, then the skew-corrected 30-day window. The SDK
    /// stamps sent_at from the same clock as the item, so the corrected check is the device age.
    static func isStale(now: Int64, timestamp: Int64) -> Bool {
        timestamp < now - rawPastWindowMs || adjust(receivedAt: now, sentAt: nil, timestamp: timestamp).outcome == .tooOld
    }
}

/// Per-item answers a retry cannot change: the event name needs registering with a secret key
/// or in the console, the id or timestamp is out of contract, or the profile denied analytics
/// (dropped_consent is the person's choice, not a failure). They are reported once per code.
enum ItemOutcome {
    static let quietCodes: Set<String> = ["event_name_unregistered", "invalid_event_id", "dropped_consent", "too_old"]
}

/// Port of splitBatch: greedy in-order cutting where a body costs
/// overhead + sum(sizes) + one comma per extra item.
enum BatchSplitter {
    struct Result: Equatable {
        var chunks: [[Int]] = []
        var oversize: [Int] = []
    }

    static func split(sizes: [Int], maxItems: Int, maxBytes: Int, overhead: Int) -> Result {
        var result = Result()
        var current: [Int] = []
        var used = overhead
        for (index, size) in sizes.enumerated() {
            if overhead + size > maxBytes {
                result.oversize.append(index)
                continue
            }
            let extra = current.isEmpty ? size : size + 1
            if current.count == maxItems || used + extra > maxBytes {
                result.chunks.append(current)
                current = []
                used = overhead
            }
            used += current.isEmpty ? size : size + 1
            current.append(index)
        }
        if !current.isEmpty { result.chunks.append(current) }
        return result
    }
}

/// Retry decisions from x-sdk-guidance: only 429, 5xx and network failures retry, with
/// equal-jitter exponential backoff that a Retry-After header can raise but not exceed 60 s.
package enum RetryPolicy {
    static let maxDelayMs: Double = 60_000

    /// x-sdk-guidance.retry_statuses: 5xx and a time-bound 429. profile_cap_reached is a 429
    /// no amount of waiting lifts, so it is final.
    package static func isRetryable(status: Int, code: String? = nil) -> Bool {
        if status == 429 { return code != "profile_cap_reached" }
        return (500...599).contains(status)
    }

    /// `random` is in [0, 1); injected so tests can pin the jitter.
    package static func delayMs(attempt: Int, retryAfterSeconds: Double?, random: Double) -> Double {
        let base = min(maxDelayMs, 1000 * pow(2, Double(min(attempt, 16))))
        var delay = base / 2 + random * base / 2
        if let retryAfterSeconds, retryAfterSeconds > 0 {
            delay = max(delay, retryAfterSeconds * 1000)
        }
        return min(maxDelayMs, delay)
    }

    /// Retry-After is whole seconds on this API; an HTTP-date form is ignored rather than guessed.
    package static func parseRetryAfter(_ value: String?) -> Double? {
        guard let value, let seconds = Double(value.trimmingCharacters(in: .whitespaces)), seconds >= 0 else { return nil }
        return seconds
    }
}

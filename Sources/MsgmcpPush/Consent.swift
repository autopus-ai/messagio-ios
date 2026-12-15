import CryptoKit
import Foundation
import MsgmcpCDP

public enum PushConsentKind: String, Sendable, Codable, CaseIterable {
    /// 앱 푸시 광고 수신 동의.
    case ad = "push_ad"
    /// 야간(21:00-08:00) 앱 푸시 광고 수신 동의.
    case night = "push_night"
}

/// The consent wording shown and its proof (x-semantics.wording).
public struct PushConsentWording: Sendable, Equatable {
    public static let defaultWording = "광고성 정보 수신 동의 (앱 푸시)"
    public static let defaultNightWording = "야간 광고성 정보 수신 동의 (앱 푸시, 21시~08시)"
    public static let keyword = "광고"

    /// What the screen shows and hashes.
    public let effective: String
    /// Lowercase hex SHA-256 of the UTF-8 bytes of `effective`.
    public let hash: String
    /// True when a configured wording lacked 광고 and the default replaced it (KISA: "혜택 알림
    /// 동의" is not advertising consent, so it is never recorded as consent).
    public let warning: Bool

    /// Port of effectiveWording.
    public static func resolve(_ configured: String?) -> PushConsentWording {
        let usable = configured?.contains(keyword) ?? false
        let effective = usable ? configured! : defaultWording
        return PushConsentWording(effective: effective, hash: sha256Hex(effective), warning: configured != nil && !usable)
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// The processing-result notice (시행령 제62조의2) the consent UI shows after a change.
public enum PushConsentNotice {
    private static let kstOffsetMs: Int64 = 9 * 3_600_000

    /// `<sender> / <date> / 앱 푸시 (야간 )광고 수신 동의|거부 / 처리 완료`.
    public static func text(sender: String, date: String, kind: PushConsentKind, granted: Bool) -> String {
        let subject = kind == .night ? "앱 푸시 야간 광고 수신" : "앱 푸시 광고 수신"
        return "\(sender) / \(date) / \(subject) \(granted ? "동의" : "거부") / 처리 완료"
    }

    /// YYYY-MM-DD of a Unix-millisecond instant in KST (the law is Korean, whatever the device zone).
    public static func kstDate(_ millis: Int64) -> String {
        String(Timestamp.format(millis + kstOffsetMs).prefix(10))
    }
}

/// A consent change waiting to be sent: what the person chose, when, and on which screen. The
/// CIG04 item is built at send time so it carries the device id and identity current then.
struct PendingConsent: Codable, Equatable, Sendable {
    var id: String
    var values: [String: String]
    var wordingHash: String
    var screenId: String
    var fromUnsubscribeAction: Bool
    var timestamp: String

    func item(anonymousId: String, deviceId: String, userId: String?) -> [String: JSONValue] {
        var push: [String: JSONValue] = [
            "device_id": .string(deviceId), "wording_hash": .string(wordingHash), "screen_id": .string(screenId),
        ]
        // action_id admits DENIED only, so a grant made on that screen is sent as an ordinary grant.
        if fromUnsubscribeAction && !values.values.contains("GRANTED") {
            push["action_id"] = .string(PushIdentifiers.unsubscribeAction)
        }
        var item: [String: JSONValue] = [
            "type": "identify", "event_id": .string(id), "anonymous_id": .string(anonymousId),
            "timestamp": .string(timestamp), "consent": .object(values.mapValues { .string($0) }),
            "context": [
                "push": .object(push),
                "library": ["name": .string(DeviceContext.libraryName), "version": .string(DeviceContext.libraryVersion)],
            ],
        ]
        if let userId { item["user_id"] = .string(userId) }
        return item
    }
}

/// What `setPushConsent` achieved.
public enum PushConsentOutcome: Sendable, Equatable {
    /// The server applied it. `notices` are the processing-result lines to show, one per kind.
    case applied(notices: [String])
    /// Not sent yet (no device registered yet, or the network failed). It is kept and retried.
    case queued
    /// The server or the local contract check refused it; it will not be retried.
    case rejected(code: String)
}

/// Port of validatePushItem: CIG04 item checks extended with push consent, for client or
/// secret mode. Returns the first code in x-rejection-precedence, or nil.
enum PushConsentValidator {
    private static let precedence = RejectionCode.allCases.map(\.rawValue) + ["consent_wording_required"]

    static func validate(_ value: JSONValue, mode: ValidationMode, hasIdentityToken: Bool) -> String? {
        guard var base = value.objectValue else {
            return ItemValidator.validate(value, mode: mode, hasIdentityToken: hasIdentityToken)?.rawValue
        }
        var pushValues: [JSONValue] = []
        if var consent = base["consent"]?.objectValue {
            for kind in PushConsentKind.allCases {
                if let entry = consent.removeValue(forKey: kind.rawValue) { pushValues.append(entry) }
            }
            base["consent"] = consent.isEmpty && !pushValues.isEmpty ? nil : .object(consent)
        }
        var push: JSONValue?
        if var context = base["context"]?.objectValue {
            push = context.removeValue(forKey: "push")
            base["context"] = .object(context)
        }
        var codes: [String] = []
        if let code = ItemValidator.validate(.object(base), mode: mode, hasIdentityToken: hasIdentityToken) {
            codes.append(code.rawValue)
        }
        if pushValues.contains(where: { $0 != "GRANTED" && $0 != "DENIED" }) { codes.append("consent_invalid") }
        let members = push?.objectValue
        if let push {
            if base["type"] != "identify" || !contextPushValid(push) {
                codes.append("context_invalid")
            } else if let context = value.objectValue?["context"], JSONWriter.byteCount(context) > 1024 {
                codes.append("context_too_large")
            }
        }
        if mode == .client && !pushValues.isEmpty {
            if members?["wording_hash"] == nil || members?["screen_id"] == nil { codes.append("consent_wording_required") }
            if members?["action_id"] != nil && pushValues.contains("GRANTED") { codes.append("consent_not_allowed") }
        }
        return codes.min { (precedence.firstIndex(of: $0) ?? .max) < (precedence.firstIndex(of: $1) ?? .max) }
    }

    private static func contextPushValid(_ value: JSONValue) -> Bool {
        guard let members = value.objectValue, members["device_id"] != nil else { return false }
        return members.allSatisfy { key, entry in
            guard let text = entry.stringValue else { return false }
            switch key {
            case "device_id": return PushRegistrationValidator.isPrefixedHex(text, prefix: "pdv_")
            case "wording_hash": return text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            case "screen_id": return isScreenId(text)
            case "action_id": return text == PushIdentifiers.unsubscribeAction
            default: return false
            }
        }
    }

    /// ^[A-Za-z0-9_.:-]{1,64}$
    static func isScreenId(_ text: String) -> Bool {
        let bytes = text.utf8
        return (1...64).contains(bytes.count) && bytes.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || "_.:-".utf8.contains($0)
        }
    }
}

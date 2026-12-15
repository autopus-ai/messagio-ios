import Foundation
import MsgmcpCDP

/// The device's notification permission as PCL01 carries it.
public enum PushPermission: String, Sendable, Codable, CaseIterable {
    case granted, denied, provisional, unknown

    /// x-sdk-guidance.permission_mapping for iOS, keyed by the UNAuthorizationStatus case name:
    /// authorized and ephemeral are granted, provisional stays provisional, notDetermined is unknown.
    public init?(iosStatusName name: String) {
        switch name {
        case "authorized", "ephemeral": self = .granted
        case "provisional": self = .provisional
        case "denied": self = .denied
        case "notDetermined": self = .unknown
        default: return nil
        }
    }

    /// Whether the server counts a device with this permission as subscribed.
    public var subscribes: Bool { self == .granted || self == .provisional }
}

/// Everything PCL01 is re-sent for when it changes (x-sdk-guidance.register_when).
struct RegistrationSnapshot: Codable, Equatable, Sendable {
    var token: String
    var permission: PushPermission
    var userId: String?
    var reset: Bool
    var context: [String: String]
    var anonymousId: String?
}

/// The last registration the server answered 200 to.
struct AcknowledgedRegistration: Codable, Equatable, Sendable {
    var snapshot: RegistrationSnapshot
    var atMs: Int64
    var deviceId: String?
    var subscribed: Bool?
}

/// Port of planRegistration: whether to send PCL01 now, and with which previous_token.
enum RegistrationPlan {
    static let refreshIntervalMs: Int64 = 86_400_000

    struct Decision: Equatable {
        let send: Bool
        let previousToken: String?
    }

    static func decide(acknowledged: AcknowledgedRegistration?, current: RegistrationSnapshot, nowMs: Int64) -> Decision {
        guard let acknowledged else { return Decision(send: true, previousToken: nil) }
        let last = acknowledged.snapshot
        let rotated = last.token != current.token
        let changed = rotated || last.permission != current.permission || last.userId != current.userId
            || last.reset != current.reset || last.context != current.context || last.anonymousId != current.anonymousId
        let stale = nowMs - acknowledged.atMs >= refreshIntervalMs
        return Decision(send: changed || stale, previousToken: rotated ? last.token : nil)
    }
}

/// Builds the PCL01 body for an iOS device.
enum RegistrationRequest {
    static func body(
        appId: String, snapshot: RegistrationSnapshot, previousToken: String?, identityToken: String?,
        testEnrollment: String? = nil
    ) -> JSONValue {
        var body: [String: JSONValue] = [
            "app_id": .string(appId), "platform": "ios", "provider": "apns",
            "token": .string(snapshot.token), "permission": .string(snapshot.permission.rawValue),
            "anonymous_id": .string(snapshot.anonymousId ?? ""),
        ]
        if let previousToken { body["previous_token"] = .string(previousToken) }
        if snapshot.reset {
            body["reset"] = true
        } else if let userId = snapshot.userId, let identityToken {
            body["user_id"] = .string(userId)
            body["identity_token"] = .string(identityToken)
        }
        if !snapshot.context.isEmpty { body["context"] = .object(snapshot.context.mapValues { .string($0) }) }
        if let testEnrollment { body["test_enrollment"] = .string(testEnrollment) }
        return .object(body)
    }

    /// The APNs device token as the lowercase hex PCL01 expects.
    static func hex(_ deviceToken: Data) -> String {
        deviceToken.map { String(format: "%02x", $0) }.joined()
    }
}

/// Port of validateRegister: null or the code PCL01 answers before touching a device. The SDK
/// runs it before sending so a request the server could only refuse is reported locally.
enum PushRegistrationValidator {
    private static let keys: Set<String> = [
        "app_id", "platform", "provider", "token", "previous_token", "web_keys", "permission",
        "anonymous_id", "user_id", "identity_token", "reset", "context", "test_enrollment",
    ]
    private static let contextKeys: Set<String> = ["app_version", "os_version", "sdk_version", "locale", "timezone"]
    private static let providers = ["ios": "apns", "android": "fcm", "web": "webpush"]

    static func validate(_ value: JSONValue) -> String? {
        let invalid = "validation_error"
        guard let request = value.objectValue, request.keys.allSatisfy(keys.contains) else { return invalid }
        guard let appId = request["app_id"]?.stringValue, isPrefixedHex(appId, prefix: "pap_"),
              let platform = request["platform"]?.stringValue, let provider = providers[platform],
              request["provider"]?.stringValue == provider else { return invalid }
        let web = platform == "web"
        func tokenOk(_ entry: JSONValue?) -> Bool {
            guard let text = entry?.stringValue, text.utf16.count <= 4096 else { return false }
            return web ? isWebEndpoint(text) : isPrintable(text, min: 1)
        }
        guard tokenOk(request["token"]) else { return invalid }
        if let previous = request["previous_token"] {
            guard tokenOk(previous), previous != request["token"] else { return invalid }
        }
        if web != (request["web_keys"] != nil) { return invalid }
        if let keys = request["web_keys"] {
            guard let pair = keys.objectValue, pair.count == 2,
                  let p256dh = pair["p256dh"]?.stringValue, isBase64URL(p256dh, count: 87),
                  let auth = pair["auth"]?.stringValue, isBase64URL(auth, count: 22) else { return invalid }
        }
        guard let permission = request["permission"]?.stringValue, PushPermission(rawValue: permission) != nil,
              let anonymousId = request["anonymous_id"]?.stringValue, ItemRules.isValidAnonymousId(anonymousId) else {
            return invalid
        }
        if let reset = request["reset"], reset != .bool(true) || request["user_id"] != nil { return invalid }
        if request["identity_token"] != nil && request["user_id"] == nil { return invalid }
        if let context = request["context"] {
            guard let members = context.objectValue, members.allSatisfy({ key, entry in
                contextKeys.contains(key) && (entry.stringValue.map { ItemRules.chars($0) <= 64 } ?? false)
            }) else { return invalid }
        }
        if let enrollment = request["test_enrollment"] {
            guard let text = enrollment.stringValue, isTestEnrollment(text) else { return invalid }
        }
        if request["user_id"] != nil && request["identity_token"] == nil { return "identity_token_required" }
        return nil
    }

    static func isPrefixedHex(_ text: String, prefix: String) -> Bool {
        guard text.hasPrefix(prefix) else { return false }
        let rest = text.utf8.dropFirst(prefix.utf8.count)
        return rest.count == 32 && rest.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// The console test-device enrollment token: opaque, ^[!-~]{1,1024}$ (x-semantics.test_enrollment).
    static func isTestEnrollment(_ text: String) -> Bool {
        text.utf8.count <= 1024 && isPrintable(text, min: 1)
    }

    /// ^[!-~]{min,}$
    static func isPrintable(_ text: String, min: Int) -> Bool {
        let bytes = text.utf8
        return bytes.count >= min && bytes.allSatisfy { (0x21...0x7E).contains($0) }
    }

    /// ^https://[!-~]+$
    private static func isWebEndpoint(_ text: String) -> Bool {
        text.hasPrefix("https://") && isPrintable(String(text.dropFirst(8)), min: 1)
    }

    private static func isBase64URL(_ text: String, count: Int) -> Bool {
        let bytes = text.utf8
        return bytes.count == count && bytes.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

import Foundation

/// Rejection codes in the contract's x-rejection-precedence order.
public enum RejectionCode: String, Sendable, CaseIterable {
    case itemInvalid = "item_invalid"
    case invalidEventId = "invalid_event_id"
    case invalidTimestamp = "invalid_timestamp"
    case invalidAnonymousId = "invalid_anonymous_id"
    case invalidUserId = "invalid_user_id"
    case identityMissing = "identity_missing"
    case invalidEventName = "invalid_event_name"
    case propertiesInvalid = "properties_invalid"
    case propertiesTooLarge = "properties_too_large"
    case traitsInvalid = "traits_invalid"
    case traitReserved = "trait_reserved"
    case consentInvalid = "consent_invalid"
    case contextInvalid = "context_invalid"
    case contextTooLarge = "context_too_large"
    case identityTokenRequired = "identity_token_required"
    case consentNotAllowed = "consent_not_allowed"
}

package enum ValidationMode { case client, secret }

/// Port of validateItem in scripts/crm-vectors-reference.mjs. The SDK runs it in client mode
/// before queueing and again before sending, so the server never sees an item it would reject
/// for shape reasons.
package enum ItemValidator {
    private static let itemKeys: [String: Set<String>] = [
        "track": ["type", "event_id", "event", "anonymous_id", "user_id", "timestamp", "properties", "context"],
        "identify": ["type", "event_id", "anonymous_id", "user_id", "timestamp", "traits", "consent", "context"],
    ]
    private static let reservedTraits: Set<String> = ["email", "name", "external_id"]
    private static let contextShape: [String: Set<String>] = [
        "library": ["name", "version"], "app": ["id", "version", "build"], "os": ["name", "version"],
    ]

    package static func validate(_ value: JSONValue, mode: ValidationMode, hasIdentityToken: Bool) -> RejectionCode? {
        guard let item = value.objectValue, let type = item["type"]?.stringValue, let allowed = itemKeys[type],
              item.keys.allSatisfy(allowed.contains) else { return .itemInvalid }
        guard let id = item["event_id"]?.stringValue, ItemRules.isValidEventId(id) else { return .invalidEventId }
        guard let ts = item["timestamp"]?.stringValue, Timestamp.parse(ts) != nil else { return .invalidTimestamp }
        if let anon = item["anonymous_id"], !(anon.stringValue.map(ItemRules.isValidAnonymousId) ?? false) {
            return .invalidAnonymousId
        }
        if let user = item["user_id"], !(user.stringValue.map(ItemRules.isValidUserId) ?? false) {
            return .invalidUserId
        }
        if item["anonymous_id"] == nil && item["user_id"] == nil { return .identityMissing }
        if type == "track" {
            if !(item["event"]?.stringValue.map(ItemRules.isValidEventName) ?? false) { return .invalidEventName }
            if let properties = item["properties"], let code = propertiesCode(properties) { return code }
        } else {
            if let traits = item["traits"], let code = traitsCode(traits, secret: mode == .secret) { return code }
            if let consent = item["consent"], let code = consentCode(consent) { return code }
        }
        if let context = item["context"], let code = contextCode(context) { return code }
        if mode == .client {
            if (item["user_id"] != nil || item["traits"] != nil) && !hasIdentityToken { return .identityTokenRequired }
            if item["consent"]?.objectValue?["marketing"] == "GRANTED" { return .consentNotAllowed }
        }
        return nil
    }

    // Depth counts the properties object as 1 and each nested container as one more level.
    private static func propertyValueValid(_ value: JSONValue, depth: Int) -> Bool {
        switch value {
        case .string(let text): return text.utf8.count <= 1024
        case .number(let number): return number.isFinite
        case .bool, .null: return true
        case .array(let items):
            return depth < 2 && items.count <= 64 && items.allSatisfy { propertyValueValid($0, depth: depth + 1) }
        case .object(let members):
            return depth < 2 && objectValid(members, depth: depth + 1)
        }
    }

    private static func objectValid(_ members: [String: JSONValue], depth: Int) -> Bool {
        members.count <= 64 && members.allSatisfy {
            ItemRules.isValidPropertyKey($0.key) && propertyValueValid($0.value, depth: depth)
        }
    }

    static func propertiesCode(_ value: JSONValue) -> RejectionCode? {
        guard let members = value.objectValue, objectValid(members, depth: 1) else { return .propertiesInvalid }
        return JSONWriter.byteCount(value) > 8192 ? .propertiesTooLarge : nil
    }

    /// A secret key's identify may carry traits.email (a non-empty string, or null to remove the
    /// address) where the email channel runs; this SDK's publishable route keeps it reserved
    /// (x-semantics.email_trait).
    static func traitsCode(_ value: JSONValue, secret: Bool = false) -> RejectionCode? {
        guard let members = value.objectValue, members.count <= 100 else { return .traitsInvalid }
        for (key, entry) in members {
            guard ItemRules.isValidTraitKey(key) else { return .traitsInvalid }
            switch entry {
            case .null, .bool: continue
            case .number(let number) where number.isFinite: continue
            case .string(let text) where ItemRules.chars(text) <= 256: continue
            default: return .traitsInvalid
            }
        }
        if secret, let email = members["email"] {
            switch email {
            case .null: break
            case .string(let address) where !address.isEmpty: break
            default: return .traitsInvalid
            }
        }
        let reserved = members.keys.contains { reservedTraits.contains($0) && !(secret && $0 == "email") }
        return reserved ? .traitReserved : nil
    }

    private static func consentCode(_ value: JSONValue) -> RejectionCode? {
        guard let members = value.objectValue, !members.isEmpty else { return .consentInvalid }
        let valid = members.allSatisfy { key, entry in
            (key == "analytics" || key == "marketing") && (entry == "GRANTED" || entry == "DENIED")
        }
        return valid ? nil : .consentInvalid
    }

    private static func contextCode(_ value: JSONValue) -> RejectionCode? {
        guard let members = value.objectValue else { return .contextInvalid }
        func shortString(_ entry: JSONValue) -> Bool {
            entry.stringValue.map { ItemRules.chars($0) <= 64 } ?? false
        }
        for (key, entry) in members {
            if key == "locale" || key == "timezone" {
                if !shortString(entry) { return .contextInvalid }
            } else if let fields = contextShape[key] {
                guard let nested = entry.objectValue,
                      nested.allSatisfy({ fields.contains($0.key) && shortString($0.value) }) else { return .contextInvalid }
                // The reference uses JavaScript truthiness, so an empty name or version also fails.
                if key == "library" && (nested["name"]?.stringValue ?? "").isEmpty { return .contextInvalid }
                if key == "library" && (nested["version"]?.stringValue ?? "").isEmpty { return .contextInvalid }
            } else {
                return .contextInvalid
            }
        }
        return JSONWriter.byteCount(value) > 1024 ? .contextTooLarge : nil
    }
}

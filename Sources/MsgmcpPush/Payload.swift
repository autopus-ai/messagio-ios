import Foundation
import MsgmcpCDP

/// Fixed names of the push wire (push-client.schema.json, pushcontract).
public enum PushIdentifiers {
    public static let unsubscribeAction = "msgmcp_unsubscribe"
    public static let unsubscribeLabel = "수신거부"
    public static let adCategory = "MSGMCP_AD"
    public static let defaultScreenId = "msgmcp.consent.v1"
    /// UNNotificationDefaultActionIdentifier and UNNotificationDismissActionIdentifier, spelled
    /// out so the tap logic stays testable without UserNotifications.
    public static let defaultAction = "com.apple.UNNotificationDefaultActionIdentifier"
    public static let dismissAction = "com.apple.UNNotificationDismissActionIdentifier"
}

/// What a tap on the body or on an action opens.
public enum PushOpenKind: String, Sendable, Equatable {
    /// An http(s) page.
    case link
    /// Anything else with a target: handed to the app's deep link callback.
    case deepLink = "deep_link"
    /// No target: just the app.
    case app
    /// The SDK consent screen (the 수신거부 action), with no login.
    case consentScreen = "consent_screen"
}

public struct PushTap: Sendable, Equatable {
    public let kind: PushOpenKind
    public let target: String?
}

public struct PushAction: Sendable, Equatable {
    public let id: String
    public let label: String
    public let opens: PushOpenKind
    public let target: String?
    /// The receipt a tap posts (`opened`), or nil for the 수신거부 action.
    public let receipt: PushReceiptEvent?
}

/// A received 메시지오 push, normalised from the APNs body (aps, the msgmcp object, msgmcp_rt).
/// Port of render() in scripts/push-vectors-reference.mjs for the ios transport.
public struct MsgmcpPushPayload: Sendable, Equatable {
    public let receiptToken: String?
    /// Drawn verbatim: the server already inserted (광고), the sender name and the footer.
    public let title: String?
    public let body: String?
    public let image: String?
    public let ad: Bool
    public let tap: PushTap
    public let actions: [PushAction]
    public let data: [String: String]
    public let unsubscribeURL: String?

    /// Customer buttons read from a push; anything beyond is ignored.
    public static let maxCustomerButtons = 2

    /// nil when the message has no msgmcp object: it is not a 메시지오 push and belongs to the app.
    public static func parse(_ message: JSONValue) -> MsgmcpPushPayload? {
        guard let root = message.objectValue, let custom = root["msgmcp"]?.objectValue else { return nil }
        let aps = root["aps"]?.objectValue
        var title: String?
        var body: String?
        switch aps?["alert"] {
        case .object(let alert)?:
            title = alert["title"]?.stringValue
            body = alert["body"]?.stringValue
        case .string(let text)?:
            body = text
        default:
            break
        }
        let ad = aps?["category"]?.stringValue == PushIdentifiers.adCategory || custom["ad"] == .bool(true)
        var actions: [PushAction] = []
        if case .array(let buttons)? = custom["buttons"] {
            for entry in buttons.prefix(maxCustomerButtons) {
                guard let button = entry.objectValue, let id = button["id"]?.stringValue,
                      let label = button["label"]?.stringValue, let url = button["url"]?.stringValue else { continue }
                actions.append(PushAction(id: id, label: label, opens: opens(url), target: url, receipt: .opened))
            }
        }
        if ad {
            actions.append(PushAction(
                id: PushIdentifiers.unsubscribeAction, label: PushIdentifiers.unsubscribeLabel,
                opens: .consentScreen, target: nil, receipt: nil
            ))
        }
        let url = nonEmpty(custom["url"]?.stringValue)
        let tap: PushTap
        if let deepLink = nonEmpty(custom["deep_link"]?.stringValue) {
            tap = PushTap(kind: .deepLink, target: deepLink)
        } else if let url {
            tap = PushTap(kind: opens(url), target: url)
        } else {
            tap = PushTap(kind: .app, target: nil)
        }
        var data: [String: String] = [:]
        for (key, value) in custom["data"]?.objectValue ?? [:] {
            if let text = value.stringValue { data[key] = text }
        }
        return MsgmcpPushPayload(
            receiptToken: nonEmpty(root["msgmcp_rt"]?.stringValue), title: title, body: body,
            image: nonEmpty(custom["image"]?.stringValue), ad: ad, tap: tap, actions: actions, data: data,
            unsubscribeURL: nonEmpty(custom["unsubscribe_url"]?.stringValue)
        )
    }

    /// Parses UNNotificationContent.userInfo (or the userInfo of a remote notification).
    public static func parse(userInfo: [AnyHashable: Any]) -> MsgmcpPushPayload? {
        var members: [String: JSONValue] = [:]
        for (key, value) in userInfo {
            guard let key = key as? String, let converted = JSONValue.foundation(value) else { continue }
            members[key] = converted
        }
        return parse(.object(members))
    }

    /// The image the Notification Service Extension attaches: https only.
    public var imageURL: URL? {
        guard let image, image.hasPrefix("https://") else { return nil }
        return URL(string: image)
    }

    /// The action a tap with `identifier` stands for: the body for the default action, the
    /// matching button otherwise. nil for the dismiss action or an unknown identifier.
    public func open(actionIdentifier identifier: String) -> PushAction? {
        if identifier == PushIdentifiers.defaultAction {
            return PushAction(id: identifier, label: "", opens: tap.kind, target: tap.target, receipt: .opened)
        }
        return actions.first { $0.id == identifier }
    }

    static func opens(_ target: String?) -> PushOpenKind {
        guard let target, !target.isEmpty else { return .app }
        return target.hasPrefix("https://") || target.hasPrefix("http://") ? .link : .deepLink
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}

extension JSONValue {
    /// Converts a Foundation property-list value (as found in a notification's userInfo).
    /// NSNumber booleans stay booleans; unsupported values yield nil.
    static func foundation(_ value: Any) -> JSONValue? {
        switch value {
        case let text as String:
            return .string(text)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            return .number(number.doubleValue)
        case let list as [Any]:
            return .array(list.compactMap(foundation))
        case let map as [AnyHashable: Any]:
            var members: [String: JSONValue] = [:]
            for (key, entry) in map {
                guard let key = key as? String, let converted = foundation(entry) else { continue }
                members[key] = converted
            }
            return .object(members)
        case is NSNull:
            return .null
        default:
            return nil
        }
    }
}

import CryptoKit
import Foundation

/// Notification categories for 메시지오 pushes. iOS draws actions from a category registered
/// ahead of time, so:
/// - an ad push without customer buttons uses `MSGMCP_AD`, whose only action is 수신거부;
/// - a push with customer buttons gets a category derived from its actions
///   (`MSGMCP_BTN_<hash>`), which the Notification Service Extension registers on the fly. On an
///   ad push it still ends with 수신거부, so the direct-link unsubscribe is never lost.
public enum MsgmcpAdCategory {
    public static let identifier = PushIdentifiers.adCategory
    static let buttonPrefix = "MSGMCP_BTN_"
    /// Derived categories kept registered at once. Registered categories are an unordered set,
    /// so at the cap an arbitrary earlier derived category makes room.
    static let maxButtonCategories = 32

    /// The category a push should be shown with, or nil to keep what APNs sent.
    public static func categoryIdentifier(for payload: MsgmcpPushPayload) -> String? {
        let customer = payload.actions.filter { $0.opens != .consentScreen }
        if customer.isEmpty { return payload.ad ? identifier : nil }
        let key = payload.actions.map { "\($0.id)\u{1F}\($0.label)" }.joined(separator: "\u{1E}")
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return buttonPrefix + digest
    }
}

#if canImport(UIKit) && !os(watchOS)
import UserNotifications

extension MsgmcpAdCategory {
    /// `MSGMCP_AD` with the 수신거부 action. The action opens the app in the foreground, where
    /// `MsgmcpPush.handle(_:)` answers `.consentScreen`; no login may be asked for.
    public static func make() -> UNNotificationCategory {
        UNNotificationCategory(identifier: identifier, actions: [unsubscribeAction()], intentIdentifiers: [], options: [])
    }

    /// Registers `MSGMCP_AD` next to the app's own categories. Call once at launch.
    public static func register(center: UNUserNotificationCenter = .current()) async {
        await install(make(), center: center)
    }

    /// The derived category for a push with customer buttons, or nil when `MSGMCP_AD` or the
    /// category APNs sent already fits.
    public static func category(for payload: MsgmcpPushPayload) -> UNNotificationCategory? {
        guard let id = categoryIdentifier(for: payload), id != identifier else { return nil }
        let actions = payload.actions.map { action -> UNNotificationAction in
            action.opens == .consentScreen
                ? unsubscribeAction()
                : UNNotificationAction(identifier: action.id, title: action.label, options: [.foreground])
        }
        return UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: [], options: [])
    }

    /// Adds `category` to the registered set if missing, keeping at most `maxButtonCategories`
    /// derived ones, and always keeping `MSGMCP_AD`.
    static func install(_ category: UNNotificationCategory, center: UNUserNotificationCenter) async {
        var registered = await center.notificationCategories()
        if registered.contains(where: { $0.identifier == category.identifier }) { return }
        let derived = registered.filter { $0.identifier.hasPrefix(buttonPrefix) }
        if derived.count >= maxButtonCategories, let oldest = derived.first {
            registered.remove(oldest)
        }
        registered.insert(category)
        if !registered.contains(where: { $0.identifier == identifier }) { registered.insert(make()) }
        center.setNotificationCategories(registered)
    }

    private static func unsubscribeAction() -> UNNotificationAction {
        UNNotificationAction(
            identifier: PushIdentifiers.unsubscribeAction, title: PushIdentifiers.unsubscribeLabel, options: [.foreground]
        )
    }
}
#endif

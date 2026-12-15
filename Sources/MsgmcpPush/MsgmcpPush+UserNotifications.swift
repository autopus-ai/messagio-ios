#if canImport(UIKit) && !os(watchOS)
import UIKit
import UserNotifications

extension PushPermission {
    /// x-sdk-guidance.permission_mapping for UNAuthorizationStatus.
    public init(_ status: UNAuthorizationStatus) {
        switch status {
        case .authorized: self = .granted
        case .provisional: self = .provisional
        case .denied: self = .denied
        case .notDetermined: self = .unknown
        #if os(iOS)
        case .ephemeral: self = .granted
        #endif
        @unknown default: self = .unknown
        }
    }
}

/// Unverified on a real device: this file compiles only for UIKit platforms and the package's
/// tests run on macOS.
extension MsgmcpPush {
    /// Asks for notification permission and registers for remote notifications. With
    /// `provisional: true` iOS grants quiet delivery to Notification Center without a prompt;
    /// the device then registers as `provisional` and is subscribed.
    @discardableResult
    public func requestAuthorization(
        provisional: Bool = false, options: UNAuthorizationOptions = [.alert, .sound, .badge]
    ) async -> PushPermission {
        var requested = options
        if provisional { requested.insert(.provisional) }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: requested)
        let permission = await refreshPermission()
        await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
        return permission
    }

    /// Reads the current authorisation and reports it. Call when the app becomes active, since
    /// the person may have changed it in Settings.
    @discardableResult
    public func refreshPermission() async -> PushPermission {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        let permission = PushPermission(settings.authorizationStatus)
        setPermission(permission)
        return permission
    }

    /// Call from `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    @discardableResult
    public func handle(_ response: UNNotificationResponse) -> PushOpenResult {
        handleNotification(
            userInfo: response.notification.request.content.userInfo, actionIdentifier: response.actionIdentifier
        )
    }
}
#endif

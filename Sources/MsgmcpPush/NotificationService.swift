import Foundation
import MsgmcpCDP

/// What the Notification Service Extension needs. The extension is its own process with its
/// own bundle id, so the app's values are spelled out rather than read from Bundle.main.
public struct MsgmcpServiceConfiguration: Sendable {
    public var publishableKey: String
    public var endpoint: URL
    /// The containing app's bundle id, sent as Msgmcp-App-Id (the extension's own id is not
    /// in the key's allowed_app_ids).
    public var appIdHeader: String?
    /// The App Group shared with the app: receipts the extension could not post wait there.
    public var appGroup: String?

    public init(
        publishableKey: String, endpoint: URL = URL(string: "https://api.messag.io")!,
        appIdHeader: String?, appGroup: String? = nil
    ) {
        self.publishableKey = publishableKey
        self.endpoint = endpoint
        self.appIdHeader = appIdHeader
        self.appGroup = appGroup
    }
}

/// Posts the `delivered` receipt from the extension right away (it may be killed at any
/// moment). A receipt that fails for a retryable reason goes to the App Group inbox, which the
/// app drains into its own queue and sends on its batch timer.
struct DeliveredReceiptPoster: Sendable {
    let client: PushClient
    let inbox: ReceiptInbox?
    let clock: CDPClock
    let uuid: UUIDGenerator

    init(client: PushClient, inbox: ReceiptInbox?, clock: CDPClock = SystemClock(), uuid: UUIDGenerator = SystemUUIDGenerator()) {
        self.client = client
        self.inbox = inbox
        self.clock = clock
        self.uuid = uuid
    }

    init(configuration: MsgmcpServiceConfiguration, transport: HTTPTransport = URLSessionTransport()) {
        self.init(
            client: PushClient(
                endpoint: configuration.endpoint, publishableKey: configuration.publishableKey,
                appIdHeader: configuration.appIdHeader, transport: transport
            ),
            inbox: configuration.appGroup.flatMap(ReceiptInbox.appGroup)
        )
    }

    func receipt(for token: String) -> PushReceipt? {
        guard PushReceipt.isValidToken(token) else { return nil }
        let now = Timestamp.format(clock.nowMilliseconds())
        return PushReceipt(id: uuid.next().lowercased(), receiptToken: token, event: .delivered, timestamp: now)
    }

    /// True once the server answered; a duplicate or receipt_invalid also counts as answered.
    @discardableResult
    func post(_ receipt: PushReceipt) async -> Bool {
        let body = ReceiptBatch.body([receipt], sentAt: Timestamp.format(clock.nowMilliseconds()))
        switch await client.send(path: PushClient.receiptsPath, body: body) {
        case .ok:
            return true
        case .retry:
            park(receipt)
            return false
        case .drop, .identityRejected:
            return false
        }
    }

    /// Hands a receipt to the app through the inbox. Used on a retryable failure and when the
    /// extension runs out of time before the post finished (a later duplicate is harmless).
    func park(_ receipt: PushReceipt) {
        try? inbox?.write(receipt)
    }
}

#if canImport(UIKit) && !os(watchOS)
import UserNotifications

/// Notification Service Extension helper. Subclass it as the extension's principal class and
/// override `msgmcpConfiguration`; or call `MsgmcpNotificationContent.prepare` from your own
/// extension. For a 메시지오 push it attaches the image, posts `delivered` and applies the
/// category (MSGMCP_AD with 수신거부, or one derived from the customer buttons). Any other push
/// passes through untouched.
///
/// Unverified on a real device: this file compiles only for UIKit platforms.
open class MsgmcpNotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNNotificationContent?
    private var pendingReceipt: (poster: DeliveredReceiptPoster, receipt: PushReceipt)?

    /// Override to supply the publishable key, endpoint, app id and App Group.
    open var msgmcpConfiguration: MsgmcpServiceConfiguration? { nil }

    open override func didReceive(
        _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        guard let configuration = msgmcpConfiguration,
              let payload = MsgmcpPushPayload.parse(userInfo: request.content.userInfo) else {
            return contentHandler(request.content)
        }
        let poster = DeliveredReceiptPoster(configuration: configuration)
        let receipt = payload.receiptToken.flatMap(poster.receipt(for:))
        lock.synchronized {
            self.contentHandler = contentHandler
            bestAttempt = request.content
            pendingReceipt = receipt.map { (poster, $0) }
        }
        Task {
            async let posted: Bool = Self.post(receipt, with: poster)
            let content = await MsgmcpNotificationContent.prepare(request.content, payload: payload)
            lock.synchronized { bestAttempt = content }
            if await posted { lock.synchronized { pendingReceipt = nil } }
            finish()
        }
    }

    open override func serviceExtensionTimeWillExpire() {
        if let pending = lock.synchronized({ pendingReceipt }) { pending.poster.park(pending.receipt) }
        finish()
    }

    private static func post(_ receipt: PushReceipt?, with poster: DeliveredReceiptPoster) async -> Bool {
        guard let receipt else { return true }
        return await poster.post(receipt)
    }

    /// Delivers the best content so far, exactly once.
    private func finish() {
        let (handler, content) = lock.synchronized { () -> (((UNNotificationContent) -> Void)?, UNNotificationContent?) in
            defer { contentHandler = nil }
            return (contentHandler, bestAttempt)
        }
        if let handler, let content { handler(content) }
    }
}

public enum MsgmcpNotificationContent {
    /// The content to show for a 메시지오 push: the category applied and the image attached.
    public static func prepare(_ original: UNNotificationContent, payload: MsgmcpPushPayload) async -> UNNotificationContent {
        guard let content = original.mutableCopy() as? UNMutableNotificationContent else { return original }
        if let category = MsgmcpAdCategory.category(for: payload) {
            await MsgmcpAdCategory.install(category, center: .current())
            content.categoryIdentifier = category.identifier
        } else if let id = MsgmcpAdCategory.categoryIdentifier(for: payload) {
            await MsgmcpAdCategory.install(MsgmcpAdCategory.make(), center: .current())
            content.categoryIdentifier = id
        }
        if let url = payload.imageURL, let attachment = await attachment(from: url) {
            content.attachments = [attachment]
        }
        return content
    }

    /// Downloads an https image into a file whose extension UNNotificationAttachment can type.
    static func attachment(from url: URL) async -> UNNotificationAttachment? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let downloaded = await download(request),
              (downloaded.1 as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) ?? false else { return nil }
        let (location, response) = downloaded
        let suffix = fileExtension(url: url, mimeType: response.mimeType)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + suffix)
        guard (try? FileManager.default.moveItem(at: location, to: target)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "msgmcp-image", url: target, options: nil)
    }

    private static func download(_ request: URLRequest) async -> (URL, URLResponse)? {
        try? await URLSession.shared.download(for: request)
    }

    static func fileExtension(url: URL, mimeType: String?) -> String {
        switch mimeType?.lowercased() {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/jpeg", "image/jpg": return "jpg"
        default:
            let ext = url.pathExtension.lowercased()
            return ["png", "gif", "jpg", "jpeg"].contains(ext) ? ext : "jpg"
        }
    }
}
#endif

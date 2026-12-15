import Foundation
import MsgmcpCDP

public struct PushConfiguration: Sendable {
    /// The push app (pap_<32 lowercase hex>) from the console.
    public var pushAppId: String
    /// The name shown in the processing-result notice ("[전송자] / 날짜 / … / 처리 완료").
    public var senderName: String
    /// A customised ad consent wording. It must contain 광고; otherwise the SDK reports
    /// `.consentWordingWithoutAd` and shows and hashes the default wording instead.
    public var consentWording: String?
    /// A customised night consent wording, with the same rule.
    public var nightConsentWording: String?
    /// The App Group shared with the Notification Service Extension, so receipts it could not
    /// post reach the app. Without it the extension posts directly only.
    public var appGroup: String?
    public var onDiagnostic: (@Sendable (PushDiagnostic) -> Void)?

    public init(
        pushAppId: String, senderName: String, consentWording: String? = nil, nightConsentWording: String? = nil,
        appGroup: String? = nil, onDiagnostic: (@Sendable (PushDiagnostic) -> Void)? = nil
    ) {
        self.pushAppId = pushAppId
        self.senderName = senderName
        self.consentWording = consentWording
        self.nightConsentWording = nightConsentWording
        self.appGroup = appGroup
        self.onDiagnostic = onDiagnostic
    }

    /// The wording a consent screen shows for `kind`.
    public func wording(for kind: PushConsentKind) -> PushConsentWording {
        switch kind {
        case .ad: return .resolve(consentWording)
        case .night: return .resolve(nightConsentWording ?? PushConsentWording.defaultNightWording)
        }
    }
}

public enum PushConfigurationError: Error, Equatable {
    case invalidPushAppId
    case invalidPublishableKey
}

public enum PushDiagnostic: Sendable, Equatable {
    /// A PCL01 request failed the local contract check and was not sent.
    case registrationInvalid(code: String)
    case registrationFailed(status: Int, code: String?)
    case registrationRetry(attempt: Int, delayMs: Double)
    /// The server no longer accepts the identity token; registration continues without user_id.
    case identityTokenRejected
    case receiptsDropped(status: Int, code: String?, count: Int)
    /// Receipts whose token failed verification (receipt_invalid). Final.
    case receiptsRejected(count: Int)
    case receiptQueueOverflow(dropped: Int)
    case deliveryRetry(attempt: Int, delayMs: Double)
    case consentWordingWithoutAd(configured: String)
    case consentRejected(code: String)
    case storageFailure(String)
}

/// Supplies the CDP SDK's identity to push: the anonymous id and the identify/reset calls.
/// MsgmcpCDP conforms; tests inject a stub.
public protocol PushIdentityHost: Sendable {
    func anonymousId() async -> String
    func identify(userId: String, token: String, traits: [String: JSONValue]?)
    func reset()
}

extension MsgmcpCDP: PushIdentityHost {
    /// Read through the CDP command channel, so it reflects every reset submitted before it.
    public func anonymousId() async -> String {
        await inspect().anonymousId
    }
}

/// Everything push touches outside its own memory.
public struct PushDependencies: Sendable {
    public var transport: HTTPTransport
    public var clock: CDPClock
    public var keyValueStore: KeyValueStore
    /// Holds the identity token push registers with (separate from the CDP item).
    public var tokenStore: SecureTokenStore
    public var receiptStorage: QueueStorage?
    public var inbox: ReceiptInbox?
    public var random: RandomSource
    public var uuid: UUIDGenerator
    public var scheduler: CDPScheduler

    public init(
        transport: HTTPTransport, clock: CDPClock, keyValueStore: KeyValueStore, tokenStore: SecureTokenStore,
        receiptStorage: QueueStorage?, inbox: ReceiptInbox?, random: RandomSource, uuid: UUIDGenerator,
        scheduler: CDPScheduler
    ) {
        self.transport = transport
        self.clock = clock
        self.keyValueStore = keyValueStore
        self.tokenStore = tokenStore
        self.receiptStorage = receiptStorage
        self.inbox = inbox
        self.random = random
        self.uuid = uuid
        self.scheduler = scheduler
    }

    /// The CDP client's transport, clock and stores, plus push's own receipt file and Keychain item.
    public static func live(sharing cdp: CDPDependencies, appGroup: String?) -> PushDependencies {
        PushDependencies(
            transport: cdp.transport, clock: cdp.clock, keyValueStore: cdp.keyValueStore,
            tokenStore: KeychainTokenStore(service: "com.msgmcp.push", account: "identity_token"),
            receiptStorage: FileQueueStorage.applicationSupport(subdirectory: "msgmcp-push/receipts"),
            inbox: appGroup.flatMap(ReceiptInbox.appGroup), random: cdp.random, uuid: cdp.uuid, scheduler: cdp.scheduler
        )
    }
}

import Foundation
import MsgmcpCDP

enum PushFlushTrigger: Sendable { case manual, interval, retry }

enum PushCommand: Sendable {
    case token(String)
    case permission(PushPermission)
    case identify(userId: String, token: String)
    case reset
    case testEnrollment(String)
    case registerRetry
    case receipt(token: String, event: PushReceiptEvent)
    case consent(PendingConsent, CheckedContinuation<PushConsentOutcome, Never>)
    case flush(PushFlushTrigger, CheckedContinuation<Void, Never>?)
    case barrier(CheckedContinuation<Void, Never>)
    case inspect(CheckedContinuation<PushStateSnapshot, Never>)
}

/// What the consent screen and tests can observe of push between commands.
public struct PushStateSnapshot: Sendable, Equatable {
    public let deviceId: String?
    public let subscribed: Bool?
    public let permission: PushPermission
    public let consent: [PushConsentKind: Bool]
    public let queuedReceipts: Int
    public let pendingConsents: Int
}

/// Push's state machine. Like CDPCore it receives commands one at a time from a serial channel,
/// so a registration, a receipt flush and a consent send never interleave.
actor PushCore {
    static let registrationKey = "msgmcp.push.registration"
    static let userIdKey = "msgmcp.push.user_id"
    static let pendingResetKey = "msgmcp.push.pending_reset"
    static let pendingConsentKey = "msgmcp.push.pending_consent"
    static let consentChoiceKey = "msgmcp.push.consent."

    let config: PushConfiguration
    let cdp: CDPConfiguration
    let deps: PushDependencies
    let identity: PushIdentityHost
    let client: PushClient
    let receipts: ReceiptQueue
    let trigger: @Sendable (PushCommand) -> Void

    var token: String?
    var permission = PushPermission.unknown
    var userId: String?
    var identityToken: String?
    var pendingReset = false
    /// A console test-device enrollment token waiting for its PCL01. Memory only: never persisted.
    var pendingTestEnrollment: String?
    var acknowledged: AcknowledgedRegistration?
    var registrationAttempt = 0
    var registrationRetry: ScheduledWork?
    var pendingConsents: [PendingConsent] = []
    var consentWaiters: [String: CheckedContinuation<PushConsentOutcome, Never>] = [:]
    var deliveryAttempt = 0
    var deliveryBackoffUntil: Int64 = 0
    var deliveryRetry: ScheduledWork?
    var intervalWork: ScheduledWork?

    init(
        config: PushConfiguration, cdp: CDPConfiguration, deps: PushDependencies, identity: PushIdentityHost,
        trigger: @escaping @Sendable (PushCommand) -> Void
    ) {
        self.config = config
        self.cdp = cdp
        self.deps = deps
        self.identity = identity
        self.trigger = trigger
        client = PushClient(
            endpoint: cdp.endpoint, publishableKey: cdp.publishableKey, appIdHeader: cdp.appId, transport: deps.transport
        )
        let report = config.onDiagnostic
        receipts = ReceiptQueue(storage: deps.receiptStorage) { report?(.storageFailure($0)) }
    }

    func report(_ diagnostic: PushDiagnostic) {
        config.onDiagnostic?(diagnostic)
    }

    var nowMs: Int64 { deps.clock.nowMilliseconds() }

    func start() async {
        let store = deps.keyValueStore
        acknowledged = decode(AcknowledgedRegistration.self, store.string(forKey: Self.registrationKey))
        pendingConsents = decode([PendingConsent].self, store.string(forKey: Self.pendingConsentKey)) ?? []
        permission = acknowledged?.snapshot.permission ?? .unknown
        pendingReset = store.string(forKey: Self.pendingResetKey) == "1"
        userId = store.string(forKey: Self.userIdKey)
        do { identityToken = try deps.tokenStore.readToken() } catch { report(.storageFailure("token read failed: \(error)")) }
        for kind in [config.consentWording, config.nightConsentWording].compactMap({ $0 })
        where PushConsentWording.resolve(kind).warning {
            report(.consentWordingWithoutAd(configured: kind))
        }
        if let inbox = deps.inbox { await enqueue(inbox.drain()) }
        if await receipts.count > 0 || !pendingConsents.isEmpty { scheduleInterval() }
    }

    func handle(_ command: PushCommand) async {
        switch command {
        case .token(let value):
            token = value
            await evaluateRegistration()
        case .permission(let value):
            permission = value
            await evaluateRegistration()
        case let .identify(user, newToken):
            setIdentity(userId: user, token: newToken)
            await evaluateRegistration()
        case .reset:
            setIdentity(userId: nil, token: nil)
            pendingReset = true
            deps.keyValueStore.set("1", forKey: Self.pendingResetKey)
            await evaluateRegistration()
        case .testEnrollment(let enrollment):
            pendingTestEnrollment = enrollment
            await evaluateRegistration()
        case .registerRetry:
            registrationRetry = nil
            await evaluateRegistration()
        case let .receipt(receiptToken, event):
            guard PushReceipt.isValidToken(receiptToken) else { return }
            await enqueue([PushReceipt(
                id: deps.uuid.next(), receiptToken: receiptToken, event: event, timestamp: Timestamp.format(nowMs)
            )])
        case let .consent(pending, done):
            await submitConsent(pending, done)
        case let .flush(trigger, done):
            await flushDeliveries(trigger)
            done?.resume()
        case .barrier(let done):
            done.resume()
        case .inspect(let done):
            done.resume(returning: await snapshot())
        }
    }

    func snapshot() async -> PushStateSnapshot {
        var consent: [PushConsentKind: Bool] = [:]
        for kind in PushConsentKind.allCases {
            if let value = deps.keyValueStore.string(forKey: Self.consentChoiceKey + kind.rawValue) {
                consent[kind] = value == "GRANTED"
            }
        }
        return PushStateSnapshot(
            deviceId: acknowledged?.deviceId, subscribed: acknowledged?.subscribed, permission: permission,
            consent: consent, queuedReceipts: await receipts.count, pendingConsents: pendingConsents.count
        )
    }

    func setIdentity(userId newUser: String?, token newToken: String?) {
        userId = newUser
        identityToken = newToken
        if let newUser { deps.keyValueStore.set(newUser, forKey: Self.userIdKey) } else {
            deps.keyValueStore.removeValue(forKey: Self.userIdKey)
        }
        do {
            if let newToken { try deps.tokenStore.writeToken(newToken) } else { try deps.tokenStore.deleteToken() }
        } catch {
            report(.storageFailure("token write failed: \(error)"))
        }
    }

    /// user_id and its token while the token has more than 30 s left and names that user.
    func sendableIdentity() -> (userId: String, token: String)? {
        guard let userId, let identityToken else { return nil }
        let inspection = IdentityToken.inspect(identityToken, now: nowMs / 1000)
        guard inspection.sendable, inspection.sub == userId else { return nil }
        return (userId, identityToken)
    }

    func persist<T: Encodable>(_ value: T?, key: String) {
        guard let value, let data = try? JSONEncoder().encode(value) else {
            return deps.keyValueStore.removeValue(forKey: key)
        }
        deps.keyValueStore.set(String(decoding: data, as: UTF8.self), forKey: key)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String?) -> T? {
        text.flatMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) }
    }

    /// Context strings are capped at 64 characters by the contract.
    var registrationContext: [String: String] {
        let context = cdp.context
        let fields: [String: String?] = [
            "app_version": context.appVersion, "os_version": context.osVersion,
            "sdk_version": DeviceContext.libraryVersion, "locale": context.locale, "timezone": context.timezone,
        ]
        return fields.compactMapValues { value in
            guard let value, !value.isEmpty else { return nil }
            return String(String.UnicodeScalarView(value.unicodeScalars.prefix(64)))
        }
    }
}

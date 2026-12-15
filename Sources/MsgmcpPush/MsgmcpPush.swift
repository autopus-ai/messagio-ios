import Foundation
import MsgmcpCDP

/// What the app should do after a notification tap.
public enum PushOpenResult: Sendable, Equatable {
    /// Not a 메시지오 push: handle it yourself.
    case notMsgmcp
    /// Open this: `.link` an http(s) page, `.deepLink` an app link, `.app` just the app.
    case open(PushTap)
    /// The 수신거부 action: present `MsgmcpConsentView` with `origin: .unsubscribeAction`
    /// directly, without asking the person to log in. No receipt is posted.
    case consentScreen
    /// A dismiss or an action this SDK does not know.
    case none
}

/// 메시지오 app push for iOS: device registration (PCL01), receipts (PCL03) and push consent with
/// wording proof. It shares the key, endpoint, app id and anonymous id of a `MsgmcpCDP` client.
///
/// Calls return immediately and are applied in call order on one background worker.
public final class MsgmcpPush: Sendable {
    public let configuration: PushConfiguration
    private let identity: PushIdentityHost
    private let uuid: UUIDGenerator
    private let clock: CDPClock
    private let channel: AsyncStream<PushCommand>.Continuation
    private let worker: Task<Void, Never>

    public convenience init(cdp: MsgmcpCDP, configuration: PushConfiguration) throws {
        try self.init(
            configuration: configuration, client: cdp.configuration,
            dependencies: .live(sharing: cdp.dependencies, appGroup: configuration.appGroup), identity: cdp
        )
    }

    public init(
        configuration: PushConfiguration, client: CDPConfiguration, dependencies: PushDependencies,
        identity: PushIdentityHost
    ) throws {
        guard PushRegistrationValidator.isPrefixedHex(configuration.pushAppId, prefix: "pap_") else {
            throw PushConfigurationError.invalidPushAppId
        }
        guard PushRegistrationValidator.isPrefixedHex(client.publishableKey, prefix: "pk_") else {
            throw PushConfigurationError.invalidPublishableKey
        }
        self.configuration = configuration
        self.identity = identity
        uuid = dependencies.uuid
        clock = dependencies.clock
        var captured: AsyncStream<PushCommand>.Continuation!
        let stream = AsyncStream<PushCommand>(bufferingPolicy: .unbounded) { captured = $0 }
        let channel: AsyncStream<PushCommand>.Continuation = captured
        let core = PushCore(config: configuration, cdp: client, deps: dependencies, identity: identity) { command in
            channel.yield(command)
        }
        self.channel = channel
        worker = Task {
            await core.start()
            for await command in stream {
                await core.handle(command)
            }
            await core.cancelTimers()
        }
    }

    deinit {
        channel.finish()
    }

    /// Call from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`. Registers
    /// the device, and re-registers with previous_token when the OS rotated the token.
    public func register(deviceToken: Data) {
        channel.yield(.token(RegistrationRequest.hex(deviceToken)))
    }

    /// Registers a token already in its PCL01 form (lowercase hex, or a simulator token).
    public func register(token: String) {
        channel.yield(.token(token))
    }

    /// Reports the notification permission; a change re-registers the device.
    public func setPermission(_ permission: PushPermission) {
        channel.yield(.permission(permission))
    }

    /// Identifies the CDP client and moves this device to the user's profile. `token` is the
    /// identity token your backend signed for `userId`.
    public func identify(userId: String, token: String, traits: [String: JSONValue]? = nil) {
        identity.identify(userId: userId, token: token, traits: traits)
        channel.yield(.identify(userId: userId, token: token))
    }

    /// Logout: resets the CDP client (new anonymous id) and moves this device to that new
    /// anonymous profile with `reset: true`. Profile consent stops applying to the device;
    /// consent given on the device itself stays with it.
    public func reset() {
        identity.reset()
        channel.yield(.reset)
    }

    /// Enrolls this device as a console test device. `token` is the text of the QR the member
    /// scanned in the console; it is sent once, with the next registration (even when nothing
    /// else changed), and kept in memory only. Returns false, reports `.registrationInvalid` and
    /// sends nothing when the text cannot be an enrollment token. A refusal from the server
    /// (test_enrollment_invalid, test_device_limit) is reported as `.registrationFailed`.
    @discardableResult
    public func enrollTestDevice(_ token: String) -> Bool {
        guard PushRegistrationValidator.isTestEnrollment(token) else {
            configuration.onDiagnostic?(.registrationInvalid(code: "validation_error"))
            return false
        }
        channel.yield(.testEnrollment(token))
        return true
    }

    /// Handles a notification tap: posts `opened` for the body or a customer button and says
    /// what to open. The 수신거부 action posts nothing and asks for the consent screen.
    @discardableResult
    public func handleNotification(userInfo: [AnyHashable: Any], actionIdentifier: String) -> PushOpenResult {
        guard let payload = MsgmcpPushPayload.parse(userInfo: userInfo) else { return .notMsgmcp }
        if actionIdentifier == PushIdentifiers.unsubscribeAction { return .consentScreen }
        guard let action = payload.open(actionIdentifier: actionIdentifier) else { return .none }
        if let token = payload.receiptToken, action.receipt == .opened {
            channel.yield(.receipt(token: token, event: .opened))
        }
        return .open(PushTap(kind: action.opens, target: action.target))
    }

    /// Records ad or night push consent with proof of the wording shown. `wording` defaults to
    /// the configured wording for the kind being set; a wording without 광고 is replaced by the
    /// default. `fromUnsubscribeAction` marks a DENY made on the screen the 수신거부 action opened.
    @discardableResult
    public func setPushConsent(
        ad: Bool? = nil, night: Bool? = nil, wording: String? = nil,
        screenId: String = PushIdentifiers.defaultScreenId, fromUnsubscribeAction: Bool = false
    ) async -> PushConsentOutcome {
        var values: [String: String] = [:]
        if let ad { values[PushConsentKind.ad.rawValue] = ad ? "GRANTED" : "DENIED" }
        if let night { values[PushConsentKind.night.rawValue] = night ? "GRANTED" : "DENIED" }
        guard !values.isEmpty else { return .rejected(code: "consent_invalid") }
        guard PushConsentValidator.isScreenId(screenId) else { return .rejected(code: "context_invalid") }
        let shown: PushConsentWording
        if let wording {
            shown = .resolve(wording)
            if shown.warning { configuration.onDiagnostic?(.consentWordingWithoutAd(configured: wording)) }
        } else {
            shown = configuration.wording(for: ad != nil ? .ad : .night)
        }
        let pending = PendingConsent(
            id: newId(), values: values, wordingHash: shown.hash, screenId: screenId,
            fromUnsubscribeAction: fromUnsubscribeAction, timestamp: Timestamp.format(clock.nowMilliseconds())
        )
        return await withCheckedContinuation { done in
            channel.yield(.consent(pending, done))
        }
    }

    /// Device id, permission, last applied consent and queue sizes, after every earlier call.
    public func state() async -> PushStateSnapshot {
        await withCheckedContinuation { done in
            channel.yield(.inspect(done))
        }
    }

    /// Sends queued receipts and consent changes now and returns once the attempt finished.
    public func flush() async {
        await withCheckedContinuation { done in
            channel.yield(.flush(.manual, done))
        }
    }

    /// Waits until every command submitted before this call has been applied. Test seam.
    func drain() async {
        await withCheckedContinuation { done in
            channel.yield(.barrier(done))
        }
    }

    private func newId() -> String {
        let id = uuid.next().lowercased()
        return ItemRules.isValidAnonymousId(id) ? id : UUID().uuidString.lowercased()
    }
}

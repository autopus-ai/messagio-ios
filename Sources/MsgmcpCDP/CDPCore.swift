import Foundation

enum FlushTrigger: Sendable { case manual, interval, threshold, retry }

enum CDPCommand: Sendable {
    case product(ProductSignal)
    case track(event: String, properties: [String: JSONValue]?)
    case identify(userId: String, token: String, traits: [String: JSONValue]?)
    case consent(analytics: Bool, marketingOptOut: Bool)
    case reset
    case flush(FlushTrigger, CheckedContinuation<Void, Never>?)
    case barrier(CheckedContinuation<Void, Never>)
    case inspect(CheckedContinuation<CDPStateSnapshot, Never>)
}

/// What a test can observe of the core between commands.
package struct CDPStateSnapshot: Sendable {
    package let queued: Int
    package let anonymousId: String
    package let hasToken: Bool
    package let consent: String
}

enum ConsentState: String { case pending, granted, denied }

/// The SDK's state machine. Commands arrive one at a time from MsgmcpCDP's serial channel,
/// so call order is preserved and a flush never interleaves with another command.
actor CDPCore {
    static let anonymousIdKey = "msgmcp.cdp.anonymous_id"
    static let consentKey = "msgmcp.cdp.consent"

    let config: CDPConfiguration
    let deps: CDPDependencies
    let clears: PendingQueueClears
    let queue: EventQueue
    let uploader: Uploader
    let trigger: @Sendable (FlushTrigger) -> Void
    private var product = ProductSession()
    var consent = ConsentState.pending
    var anonymousId = ""
    var token: String?
    var attempt = 0
    var backoffUntil: Int64 = 0
    var intervalWork: ScheduledWork?
    var retryWork: ScheduledWork?
    var quietCodesReported: Set<String> = []

    init(config: CDPConfiguration, deps: CDPDependencies, clears: PendingQueueClears, trigger: @escaping @Sendable (FlushTrigger) -> Void) {
        self.config = config
        self.deps = deps
        self.clears = clears
        self.trigger = trigger
        let report = config.onDiagnostic
        queue = EventQueue(storage: deps.queueStorage, maxItems: config.maxQueueItems) { report?(.storageFailure($0)) }
        uploader = Uploader(
            endpoint: config.endpoint, publishableKey: config.publishableKey, appId: config.appId, transport: deps.transport
        )
    }

    func report(_ diagnostic: CDPDiagnostic) {
        config.onDiagnostic?(diagnostic)
    }

    var nowMs: Int64 { deps.clock.nowMilliseconds() }

    func start() async {
        let stored = deps.keyValueStore.string(forKey: Self.anonymousIdKey)
        if let stored, ItemRules.isValidAnonymousId(stored) {
            anonymousId = stored
        } else {
            rotateAnonymousId()
        }
        do { token = try deps.tokenStore.readToken() } catch { report(.storageFailure("token read failed: \(error)")) }
        consent = ConsentState(rawValue: deps.keyValueStore.string(forKey: Self.consentKey) ?? "") ?? .pending
        switch consent {
        case .granted:
            await queue.enablePersistence()
            scheduleInterval()
        case .denied:
            await queue.clear(stopPersisting: true)
        case .pending:
            break
        }
    }

    func handle(_ command: CDPCommand) async {
        switch command {
        case let .product(signal):
            guard config.productAnalytics, consent == .granted else { return }
            for item in product.record(signal, at: nowMs) {
                await track(event: item.event, properties: item.properties)
            }
        case let .track(event, properties): await track(event: event, properties: properties)
        case let .identify(userId, token, traits): await identify(userId: userId, token: token, traits: traits)
        case let .consent(analytics, marketingOptOut):
            await setConsent(analytics: analytics, marketingOptOut: marketingOptOut)
            if !analytics { clears.complete() }
        case .reset:
            await reset()
            clears.complete()
        case let .flush(trigger, done):
            await flush(trigger)
            done?.resume()
        case let .barrier(done): done.resume()
        case let .inspect(done):
            let queued = await queue.count
            done.resume(returning: CDPStateSnapshot(
                queued: queued, anonymousId: anonymousId, hasToken: token != nil, consent: consent.rawValue
            ))
        }
    }

    /// The token's subject while it has more than 30 s left; otherwise events go out anonymous.
    func sendableIdentity() -> (token: String, sub: String)? {
        guard let token else { return nil }
        let inspection = IdentityToken.inspect(token, now: nowMs / 1000)
        guard inspection.sendable, let sub = inspection.sub else { return nil }
        return (token, sub)
    }

    func baseItem(type: String) -> [String: JSONValue] {
        var item: [String: JSONValue] = [
            "type": .string(type), "event_id": .string(newId()), "anonymous_id": .string(anonymousId),
            "timestamp": .string(Timestamp.format(nowMs)), "context": config.context.json,
        ]
        if let identity = sendableIdentity() { item["user_id"] = .string(identity.sub) }
        return item
    }

    func track(event: String, properties: [String: JSONValue]?) async {
        guard consent != .denied else { return }
        var item = baseItem(type: "track")
        item["event"] = .string(event)
        if let properties { item["properties"] = .object(properties) }
        warnAboutPii(event: event, properties: properties)
        await enqueue(item)
    }

    func identify(userId: String, token newToken: String, traits: [String: JSONValue]?) async {
        guard consent != .denied else { return }
        let inspection = IdentityToken.inspect(newToken, now: nowMs / 1000)
        guard inspection.sendable else { return report(.identityTokenNotSendable) }
        guard inspection.sub == userId else { return report(.identityTokenSubjectMismatch) }
        token = newToken
        do { try deps.tokenStore.writeToken(newToken) } catch { report(.storageFailure("token write failed: \(error)")) }
        var item = baseItem(type: "identify")
        if let traits { item["traits"] = .object(traits) }
        await enqueue(item)
    }

    func setConsent(analytics: Bool, marketingOptOut: Bool) async {
        guard analytics else {
            product = ProductSession()
            consent = .denied
            deps.keyValueStore.set(ConsentState.denied.rawValue, forKey: Self.consentKey)
            cancelTimers()
            attempt = 0
            backoffUntil = 0
            await queue.clear(stopPersisting: true)
            return
        }
        let wasGranted = consent == .granted
        consent = .granted
        deps.keyValueStore.set(ConsentState.granted.rawValue, forKey: Self.consentKey)
        await queue.enablePersistence()
        scheduleInterval()
        // Tell the profile about the grant once (and about a marketing opt-out whenever asked);
        // a publishable key may never send marketing GRANTED.
        guard !wasGranted || marketingOptOut else { return }
        var item = baseItem(type: "identify")
        var choice: [String: JSONValue] = ["analytics": "GRANTED"]
        if marketingOptOut { choice["marketing"] = "DENIED" }
        item["consent"] = .object(choice)
        await enqueue(item)
    }

    func reset() async {
        product = ProductSession()
        rotateAnonymousId()
        token = nil
        do { try deps.tokenStore.deleteToken() } catch { report(.storageFailure("token delete failed: \(error)")) }
        await queue.clear(stopPersisting: false)
        attempt = 0
        backoffUntil = 0
        retryWork?.cancel()
        retryWork = nil
    }

    func enqueue(_ item: [String: JSONValue]) async {
        let hasUser = item["user_id"] != nil
        if let code = ItemValidator.validate(.object(item), mode: .client, hasIdentityToken: hasUser) {
            return report(.itemInvalid(eventId: item["event_id"]?.stringValue, code: code))
        }
        let dropped = await queue.append(QueuedEvent(item: item))
        if dropped > 0 { report(.queueOverflow(dropped: dropped)) }
        if consent == .granted, await queue.count >= config.flushAt {
            await flush(.threshold)
        }
    }

    /// A lowercase UUIDv4, the only event id the client route accepts. An injected generator
    /// that returns anything else falls back to Foundation's random UUID.
    func newId() -> String {
        let id = deps.uuid.next().lowercased()
        return ItemRules.isValidAnonymousId(id) ? id : UUID().uuidString.lowercased()
    }

    private func rotateAnonymousId() {
        anonymousId = newId()
        deps.keyValueStore.set(anonymousId, forKey: Self.anonymousIdKey)
    }

    private func warnAboutPii(event: String, properties: [String: JSONValue]?) {
        if ItemRules.piiHint(event) { report(.piiHint(key: event)) }
        func walk(_ members: [String: JSONValue]) {
            for (key, value) in members.sorted(by: { $0.key < $1.key }) {
                if ItemRules.piiHint(key) { report(.piiHint(key: key)) }
                if case .object(let nested) = value { walk(nested) }
                if case .array(let entries) = value { entries.compactMap(\.objectValue).forEach(walk) }
            }
        }
        if let properties { walk(properties) }
    }
}

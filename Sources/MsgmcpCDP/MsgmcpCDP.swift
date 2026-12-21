import Foundation

/// The serial worker can be suspended on a network call when a caller withdraws
/// consent or resets. Stop subsequent sends synchronously, until the worker has
/// applied every pending queue clear, even if consent is immediately regranted.
final class PendingQueueClears: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var blocked: Bool { lock.synchronized { count > 0 } }
    func begin() { lock.synchronized { count += 1 } }
    func complete() { lock.synchronized { count -= 1 } }
}

/// msgmcp CRM event client for iOS apps.
///
/// Calls return immediately and are applied in call order on a single background worker, so
/// `track` from the main thread never blocks on disk or network. Until `setConsent` is called
/// events stay in memory only; nothing is persisted or sent.
public final class MsgmcpCDP: Sendable {
    private let channel: AsyncStream<CDPCommand>.Continuation
    private let worker: Task<Void, Never>
    private let clears = PendingQueueClears()
    /// The configuration and dependencies this client runs on, shared with MsgmcpPush so push
    /// registration and receipts use the same key, endpoint, app id and injected transport.
    package let configuration: CDPConfiguration
    package let dependencies: CDPDependencies

    public convenience init(configuration: CDPConfiguration) throws {
        try self.init(
            configuration: configuration,
            dependencies: .live(storageSubdirectory: configuration.storageSubdirectory)
        )
    }

    public init(configuration: CDPConfiguration, dependencies: CDPDependencies) throws {
        guard CDPConfiguration.isValidPublishableKey(configuration.publishableKey) else {
            throw CDPConfigurationError.invalidPublishableKey
        }
        var captured: AsyncStream<CDPCommand>.Continuation!
        let stream = AsyncStream<CDPCommand>(bufferingPolicy: .unbounded) { captured = $0 }
        let channel: AsyncStream<CDPCommand>.Continuation = captured
        let core = CDPCore(config: configuration, deps: dependencies, clears: clears) { trigger in
            channel.yield(.flush(trigger, nil))
        }
        self.channel = channel
        self.configuration = configuration
        self.dependencies = dependencies
        // The worker holds the core, not self, so dropping the client finishes the stream and
        // lets the worker drain what was already submitted and exit.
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

    /// Records an event. Names follow ^[a-z][a-z0-9_.:]{0,63}$ with no run of six digits;
    /// invalid events are dropped locally and reported through `onDiagnostic`.
    public func track(_ event: String, properties: [String: JSONValue]? = nil) {
        channel.yield(.track(event: event, properties: properties))
    }

    /// Signals foreground entry. BackgroundFlushObserver calls this for UIKit hosts.
    public func appOpened() { channel.yield(.product(.opened)) }

    /// Signals background entry, before the host flushes its queue.
    public func appBackgrounded() { channel.yield(.product(.backgrounded)) }

    /// Pass a stable route slug defined by the app, never a URL or a screen title.
    public func screenViewed(_ key: String) { channel.yield(.product(.screen(key))) }

    /// Pass a stable control slug defined by the app, never visible or user-entered text.
    public func elementClicked(_ key: String) { channel.yield(.product(.click(key))) }

    /// Links this device to `userId`. `token` must be an identity token your backend signed for
    /// that user (sub == userId); the SDK attaches user_id only while it has > 30 s left.
    public func identify(userId: String, token: String, traits: [String: JSONValue]? = nil) {
        channel.yield(.identify(userId: userId, token: token, traits: traits))
    }

    /// Grants or denies analytics consent. Granting persists the queue and starts sending;
    /// denying clears the queue and stops tracking. `marketingOptOut` sends marketing DENIED
    /// (a publishable key can never grant marketing consent).
    public func setConsent(analytics: Bool, marketingOptOut: Bool = false) {
        if !analytics { clears.begin() }
        channel.yield(.consent(analytics: analytics, marketingOptOut: marketingOptOut))
    }

    /// Sends everything queued so far and returns once the attempt finished.
    public func flush() async {
        await withCheckedContinuation { done in
            channel.yield(.flush(.manual, done))
        }
    }

    /// Starts a fresh anonymous identity: new anonymous id, token forgotten, queue cleared.
    /// Call on logout. Consent is kept because it belongs to the device owner's choice.
    public func reset() {
        clears.begin()
        channel.yield(.reset)
    }

    /// Waits until every command submitted before this call has been applied. Test seam.
    func drain() async {
        await withCheckedContinuation { done in
            channel.yield(.barrier(done))
        }
    }

    /// The queue size, identity and consent once every earlier command was applied. Test seam,
    /// and how MsgmcpPush reads the anonymous id after a reset.
    package func inspect() async -> CDPStateSnapshot {
        await withCheckedContinuation { done in
            channel.yield(.inspect(done))
        }
    }
}

import Foundation

public struct CDPConfiguration: Sendable {
    /// pk_<32 lowercase hex>. Not a secret: it can only write and is bound to allowed app ids.
    public var publishableKey: String
    public var endpoint: URL
    /// Sent as Msgmcp-App-Id; must be listed in the key's allowed_app_ids.
    public var appId: String?
    public var storageSubdirectory: String
    public var flushIntervalSeconds: Double
    public var flushAt: Int
    public var maxQueueItems: Int
    /// Opt-in lifecycle, screen and click signals. Requires granted analytics consent.
    public var productAnalytics = false
    public var context: DeviceContext
    /// Local drops, PII warnings and delivery problems. Called off the main thread.
    public var onDiagnostic: (@Sendable (CDPDiagnostic) -> Void)?

    public init(
        publishableKey: String,
        endpoint: URL = URL(string: "https://api.messag.io")!,
        appId: String? = Bundle.main.bundleIdentifier,
        storageSubdirectory: String = "msgmcp-cdp",
        context: DeviceContext = .current(),
        onDiagnostic: (@Sendable (CDPDiagnostic) -> Void)? = nil
    ) {
        self.publishableKey = publishableKey
        self.endpoint = endpoint
        self.appId = appId
        self.storageSubdirectory = storageSubdirectory
        self.flushIntervalSeconds = 5
        self.flushAt = 20
        self.maxQueueItems = 500
        self.context = context
        self.onDiagnostic = onDiagnostic
    }

    static func isValidPublishableKey(_ key: String) -> Bool {
        let bytes = Array(key.utf8)
        return key.hasPrefix("pk_") && bytes.count == 35
            && bytes.dropFirst(3).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public enum CDPConfigurationError: Error, Equatable {
    case invalidPublishableKey
}

/// Everything the SDK touches outside its own memory. `live` wires the production versions.
public struct CDPDependencies: Sendable {
    public var transport: HTTPTransport
    public var clock: CDPClock
    public var queueStorage: QueueStorage?
    public var keyValueStore: KeyValueStore
    public var tokenStore: SecureTokenStore
    public var random: RandomSource
    public var uuid: UUIDGenerator
    public var scheduler: CDPScheduler

    public init(
        transport: HTTPTransport, clock: CDPClock, queueStorage: QueueStorage?, keyValueStore: KeyValueStore,
        tokenStore: SecureTokenStore, random: RandomSource, uuid: UUIDGenerator, scheduler: CDPScheduler
    ) {
        self.transport = transport
        self.clock = clock
        self.queueStorage = queueStorage
        self.keyValueStore = keyValueStore
        self.tokenStore = tokenStore
        self.random = random
        self.uuid = uuid
        self.scheduler = scheduler
    }

    public static func live(storageSubdirectory: String) -> CDPDependencies {
        CDPDependencies(
            transport: URLSessionTransport(), clock: SystemClock(),
            queueStorage: FileQueueStorage.applicationSupport(subdirectory: storageSubdirectory),
            keyValueStore: UserDefaultsStore(), tokenStore: KeychainTokenStore(),
            random: SystemRandom(), uuid: SystemUUIDGenerator(), scheduler: DispatchScheduler()
        )
    }
}

public struct ServerRejection: Sendable, Equatable {
    public let eventId: String?
    public let code: String
}

public enum CDPDiagnostic: Sendable, Equatable {
    /// An event name or property key looks like personal data. Sent anyway; never blocks.
    case piiHint(key: String)
    case itemInvalid(eventId: String?, code: RejectionCode)
    case itemTooLarge(eventId: String)
    case droppedTooOld(eventId: String)
    case queueOverflow(dropped: Int)
    case identityTokenNotSendable
    case identityTokenSubjectMismatch
    case identityTokenRejected
    case batchDropped(status: Int, code: String?, count: Int)
    case itemsRejected([ServerRejection])
    /// The server dropped items with a code a retry cannot change (event_name_unregistered,
    /// invalid_event_id, dropped_consent, too_old). Reported once per code per launch.
    case serverDropped(code: String)
    case retryScheduled(attempt: Int, delayMs: Double)
    case storageFailure(String)
}

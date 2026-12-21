import Foundation
@testable import MsgmcpCDP

final class ManualClock: CDPClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64

    init(_ iso: String = "2026-10-04T00:00:00.000Z") {
        now = Timestamp.parse(iso)!
    }

    func nowMilliseconds() -> Int64 { lock.synchronized { now } }
    func advance(ms: Int64) { lock.synchronized { now += ms } }
}

struct FixedRandom: RandomSource {
    let value: Double
    func nextUnit() -> Double { value }
}

final class SequentialUUID: UUIDGenerator, @unchecked Sendable {
    private let lock = NSLock()
    private var counter = 0

    func next() -> String {
        lock.synchronized {
            counter += 1
            return String(format: "00000000-0000-4000-8000-%012x", counter)
        }
    }
}

/// Records scheduled work so tests fire timers explicitly instead of sleeping.
final class ManualScheduler: CDPScheduler, @unchecked Sendable {
    final class Work: ScheduledWork, @unchecked Sendable {
        let delay: Double
        let action: @Sendable () -> Void
        var cancelled = false
        init(delay: Double, action: @escaping @Sendable () -> Void) {
            self.delay = delay
            self.action = action
        }
        func cancel() { cancelled = true }
    }

    private let lock = NSLock()
    private var scheduled: [Work] = []

    func schedule(after seconds: Double, _ work: @escaping @Sendable () -> Void) -> ScheduledWork {
        let item = Work(delay: seconds, action: work)
        lock.synchronized { scheduled.append(item) }
        return item
    }

    var pending: [Work] { lock.synchronized { scheduled.filter { !$0.cancelled } } }

    /// Fires (and consumes) every live item scheduled with the given delay.
    func fire(delay: Double) {
        let due = lock.synchronized { () -> [Work] in
            let matches = scheduled.filter { !$0.cancelled && abs($0.delay - delay) < 0.0001 }
            matches.forEach { $0.cancelled = true }
            return matches
        }
        due.forEach { $0.action() }
    }
}

final class FakeTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [URLRequest] = []
    private var nextSend: (@Sendable () -> Void)?

    func interceptNextSend(_ callback: @escaping @Sendable () -> Void) {
        lock.synchronized { nextSend = callback }
    }
    private var scripted: [Result<HTTPResponse, Error>] = []

    /// Queues responses; once exhausted every request gets 200 with an empty rejection list.
    func enqueue(_ responses: Result<HTTPResponse, Error>...) {
        lock.synchronized { scripted.append(contentsOf: responses) }
    }

    var requests: [URLRequest] { lock.synchronized { log } }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let next = lock.synchronized { () -> Result<HTTPResponse, Error>? in
            log.append(request)
            return scripted.isEmpty ? nil : scripted.removeFirst()
        }
        let interceptor = lock.synchronized { () -> (@Sendable () -> Void)? in
            defer { nextSend = nil }
            return nextSend
        }
        interceptor?()
        let ok = HTTPResponse(status: 200, body: Data(#"{"accepted":1,"duplicate":0,"rejected":[]}"#.utf8))
        return try (next ?? .success(ok)).get()
    }

    /// Decoded request bodies, in send order.
    var bodies: [[String: JSONValue]] {
        requests.compactMap { $0.httpBody.flatMap { try? JSONValue.parse($0) }?.objectValue }
    }

    var batches: [[[String: JSONValue]]] {
        bodies.map { body in
            guard case .array(let items)? = body["batch"] else { return [] }
            return items.compactMap(\.objectValue)
        }
    }
}

final class DiagnosticLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [CDPDiagnostic] = []
    func append(_ entry: CDPDiagnostic) { lock.synchronized { entries.append(entry) } }
    var all: [CDPDiagnostic] { lock.synchronized { entries } }
}

/// A client wired entirely to fakes plus a per-test temp directory for the queue file.
struct Harness {
    let clock = ManualClock()
    let scheduler = ManualScheduler()
    let transport = FakeTransport()
    let tokens = InMemoryTokenStore()
    let defaults: InMemoryKeyValueStore
    let diagnostics = DiagnosticLog()
    let storage: FileQueueStorage
    let client: MsgmcpCDP

    init(
        consent: String? = nil, random: Double = 0, flushAt: Int = 20, endpoint: String = "https://api.messag.io",
        uuid: UUIDGenerator = SequentialUUID(), productAnalytics: Bool = false
    ) throws {
        defaults = InMemoryKeyValueStore(consent.map { [CDPCore.consentKey: $0] } ?? [:])
        storage = FileQueueStorage(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("msgmcp-cdp-tests-\(UUID().uuidString)", isDirectory: true))
        var config = CDPConfiguration(
            publishableKey: "pk_0123456789abcdef0123456789abcdef", endpoint: URL(string: endpoint)!,
            appId: "com.example.shop", context: DeviceContext(appVersion: "1.2.3", appBuild: "45", osName: "iOS",
                osVersion: "17.0.0", locale: "ko-KR", timezone: "Asia/Seoul")
        )
        config.flushAt = flushAt
        config.productAnalytics = productAnalytics
        let log = diagnostics
        config.onDiagnostic = { log.append($0) }
        let deps = CDPDependencies(
            transport: transport, clock: clock, queueStorage: storage, keyValueStore: defaults,
            tokenStore: tokens, random: FixedRandom(value: random), uuid: uuid, scheduler: scheduler
        )
        self.config = config
        self.deps = deps
        client = try MsgmcpCDP(configuration: config, dependencies: deps)
    }

    private let config: CDPConfiguration
    private let deps: CDPDependencies

    /// A second client on the same stores and queue file, as after an app restart.
    func restarted() throws -> MsgmcpCDP {
        try MsgmcpCDP(configuration: config, dependencies: deps)
    }

    var queueFileExists: Bool { FileManager.default.fileExists(atPath: storage.fileURL.path) }

    func cleanUp() {
        try? FileManager.default.removeItem(at: storage.directory)
    }
}

/// An unsigned token with the right shape; the SDK only inspects, never verifies.
func makeToken(sub: String, exp: Int64) -> String {
    let header = Base64URL.encode(Data(#"{"alg":"HS256","kid":"ik_00000000000000a1"}"#.utf8))
    let claims = Base64URL.encode(JSONWriter.data(["wid": "ws_test", "sub": .string(sub), "iat": 0, "exp": .number(Double(exp))]))
    return "\(header).\(claims).\(String(repeating: "A", count: 43))"
}

func jsonResponse(_ status: Int, _ body: String = "{}", headers: [String: String] = [:]) -> Result<HTTPResponse, Error> {
    .success(HTTPResponse(status: status, headers: headers, body: Data(body.utf8)))
}

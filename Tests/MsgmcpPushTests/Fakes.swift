import Foundation
import XCTest
@testable import MsgmcpCDP
@testable import MsgmcpPush

// The push vectors are vendored byte-for-byte from contracts/v1/crm-vectors/push
// (scripts/check-crm-vectors.sh --sync), so tests read expectations from them.
enum PushVectors {
    static func load(_ name: String) throws -> JSONValue {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Vectors"),
            "missing vector file \(name).json"
        )
        return try JSONValue.parse(Data(contentsOf: url))
    }
}

extension JSONValue {
    subscript(_ key: String) -> JSONValue? { objectValue?[key] }
    var array: [JSONValue] {
        if case .array(let items) = self { return items }
        return []
    }
    var bool: Bool? {
        if case .bool(let flag) = self { return flag }
        return nil
    }
    var string: String? { stringValue }
    /// nil for JSON null as well as for a missing member. (A bare `nil` would become .null here,
    /// since JSONValue is ExpressibleByNilLiteral.)
    var nonNull: JSONValue? {
        if case .null = self { return Optional<JSONValue>.none }
        return self
    }
}

final class ManualClock: CDPClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: Int64
    init(_ iso: String = "2026-10-14T00:00:00.000Z") { now = Timestamp.parse(iso)! }
    func nowMilliseconds() -> Int64 { lock.synchronized { now } }
    func advance(ms: Int64) { lock.synchronized { now += ms } }
}

struct FixedRandom: RandomSource {
    func nextUnit() -> Double { 0 }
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

    var pendingDelays: [Double] { lock.synchronized { scheduled.filter { !$0.cancelled }.map(\.delay) } }

    /// Fires (and consumes) every live item.
    func fireAll() {
        let due = lock.synchronized { () -> [Work] in
            let live = scheduled.filter { !$0.cancelled }
            live.forEach { $0.cancelled = true }
            return live
        }
        due.forEach { $0.action() }
    }
}

/// Answers each push route with a plausible 200 unless a response was scripted for that path.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    static let deviceId = "pdv_00000000000000000000000000000a01"
    private let lock = NSLock()
    private var log: [URLRequest] = []
    private var scripted: [String: [Result<HTTPResponse, Error>]] = [:]

    func enqueue(_ path: String, _ responses: Result<HTTPResponse, Error>...) {
        lock.synchronized { scripted[path, default: []].append(contentsOf: responses) }
    }

    var requests: [URLRequest] { lock.synchronized { log } }

    func bodies(_ path: String) -> [JSONValue] {
        requests.filter { $0.url?.path == path }.compactMap { $0.httpBody.flatMap { try? JSONValue.parse($0) } }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url?.path ?? ""
        let next = lock.synchronized { () -> Result<HTTPResponse, Error>? in
            log.append(request)
            guard var queue = scripted[path], !queue.isEmpty else { return nil }
            let first = queue.removeFirst()
            scripted[path] = queue
            return first
        }
        if let next { return try next.get() }
        switch path {
        case PushClient.devicesPath: return ok(#"{"device_id":"\#(Self.deviceId)","subscribed":true}"#)
        case PushClient.batchPath: return ok(#"{"accepted":1,"rejected":[]}"#)
        default: return ok(#"{"accepted":1,"duplicate":0,"rejected":[]}"#)
        }
    }

    private func ok(_ body: String) -> HTTPResponse { HTTPResponse(status: 200, body: Data(body.utf8)) }
}

func response(_ status: Int, _ body: String = "{}") -> Result<HTTPResponse, Error> {
    .success(HTTPResponse(status: status, body: Data(body.utf8)))
}

/// Stands in for MsgmcpCDP: an anonymous id that rotates on reset, and a log of calls.
final class StubIdentity: PushIdentityHost, @unchecked Sendable {
    private let lock = NSLock()
    private var current = "3f2b8c1e-9d4a-4b7e-8c21-5a6f0e9d1b42"
    private(set) var calls: [String] = []

    func anonymousId() async -> String { lock.synchronized { current } }
    func identify(userId: String, token: String, traits: [String: JSONValue]?) {
        lock.synchronized { calls.append("identify:\(userId)") }
    }
    func reset() {
        lock.synchronized {
            calls.append("reset")
            current = "9a1d2c3b-4e5f-4a6b-9c7d-8e9f0a1b2c3d"
        }
    }
}

final class DiagnosticLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [PushDiagnostic] = []
    func append(_ entry: PushDiagnostic) { lock.synchronized { entries.append(entry) } }
    var all: [PushDiagnostic] { lock.synchronized { entries } }
}

struct PushHarness {
    static let appId = "pap_0123456789abcdef0123456789abcdef"
    let clock = ManualClock()
    let scheduler = ManualScheduler()
    let transport = FakeTransport()
    let identity = StubIdentity()
    let store = InMemoryKeyValueStore()
    let tokens = InMemoryTokenStore()
    let diagnostics = DiagnosticLog()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("msgmcp-push-\(UUID().uuidString)")
    let push: MsgmcpPush

    init(consentWording: String? = nil) throws {
        let log = diagnostics
        let config = PushConfiguration(
            pushAppId: Self.appId, senderName: "메시지오", consentWording: consentWording, onDiagnostic: { log.append($0) }
        )
        let client = CDPConfiguration(
            publishableKey: "pk_0123456789abcdef0123456789abcdef", endpoint: URL(string: "https://api.messag.io")!,
            appId: "com.example.shop",
            context: DeviceContext(appVersion: "3.2.0", osVersion: "18.1", locale: "ko-KR", timezone: "Asia/Seoul")
        )
        let deps = PushDependencies(
            transport: transport, clock: clock, keyValueStore: store, tokenStore: tokens,
            receiptStorage: FileQueueStorage(directory: directory.appendingPathComponent("receipts")),
            inbox: ReceiptInbox(directory: directory.appendingPathComponent("inbox")),
            random: FixedRandom(), uuid: SequentialUUID(), scheduler: scheduler
        )
        push = try MsgmcpPush(configuration: config, client: client, dependencies: deps, identity: identity)
        parts = (config, client, deps)
    }

    private let parts: (PushConfiguration, CDPConfiguration, PushDependencies)

    /// A second client on the same stores and files, as after an app restart.
    func restarted() throws -> MsgmcpPush {
        try MsgmcpPush(configuration: parts.0, client: parts.1, dependencies: parts.2, identity: identity)
    }

    var inbox: ReceiptInbox { ReceiptInbox(directory: directory.appendingPathComponent("inbox")) }

    /// Fires every timer and waits for the work it queued.
    func fireTimers() async {
        scheduler.fireAll()
        await push.drain()
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

/// An unsigned token with the right shape; the SDK only inspects, never verifies.
func makeToken(sub: String, exp: Int64) -> String {
    let header = Base64URL.encode(Data(#"{"alg":"HS256","kid":"ik_00000000000000a1"}"#.utf8))
    let claims = Base64URL.encode(JSONWriter.data(["wid": "ws_test", "sub": .string(sub), "iat": 0, "exp": .number(Double(exp))]))
    return "\(header).\(claims).\(String(repeating: "A", count: 43))"
}

/// An APNs body as a userInfo dictionary, the way UserNotifications hands it over.
func userInfo(_ message: JSONValue) throws -> [AnyHashable: Any] {
    let object = try JSONSerialization.jsonObject(with: JSONWriter.data(message))
    return try XCTUnwrap(object as? [AnyHashable: Any])
}

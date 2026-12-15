import Foundation

/// Wall-clock source in Unix milliseconds, injected so tests control time without sleeping.
public protocol CDPClock: Sendable {
    func nowMilliseconds() -> Int64
}

public struct SystemClock: CDPClock {
    public init() {}
    public func nowMilliseconds() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
}

/// Uniform random numbers in [0, 1) for backoff jitter.
public protocol RandomSource: Sendable {
    func nextUnit() -> Double
}

public struct SystemRandom: RandomSource {
    public init() {}
    public func nextUnit() -> Double { Double.random(in: 0..<1) }
}

/// Produces lowercase canonical UUIDv4 strings for event ids and anonymous ids.
public protocol UUIDGenerator: Sendable {
    func next() -> String
}

public struct SystemUUIDGenerator: UUIDGenerator {
    public init() {}
    // Foundation's UUID() is a random (version 4) UUID; the contract wants it lowercase.
    public func next() -> String { UUID().uuidString.lowercased() }
}

public protocol ScheduledWork: Sendable {
    func cancel()
}

/// One-shot delayed work. The SDK reschedules its interval timer itself, so tests can fire
/// timers by hand instead of waiting for real time to pass.
public protocol CDPScheduler: Sendable {
    func schedule(after seconds: Double, _ work: @escaping @Sendable () -> Void) -> ScheduledWork
}

public struct DispatchScheduler: CDPScheduler {
    private let queue: DispatchQueue

    public init(queue: DispatchQueue = .global(qos: .utility)) {
        self.queue = queue
    }

    public func schedule(after seconds: Double, _ work: @escaping @Sendable () -> Void) -> ScheduledWork {
        let item = DispatchWorkItem(block: work)
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return DispatchWork(item: item)
    }

    private struct DispatchWork: ScheduledWork, @unchecked Sendable {
        let item: DispatchWorkItem
        func cancel() { item.cancel() }
    }
}

/// Small string preferences (anonymous id, consent state). UserDefaults in production.
public protocol KeyValueStore: Sendable {
    func string(forKey key: String) -> String?
    func set(_ value: String, forKey key: String)
    func removeValue(forKey key: String)
}

public final class UserDefaultsStore: KeyValueStore, @unchecked Sendable {
    // UserDefaults is documented as thread-safe, which is what makes @unchecked sound here.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func string(forKey key: String) -> String? { defaults.string(forKey: key) }
    public func set(_ value: String, forKey key: String) { defaults.set(value, forKey: key) }
    public func removeValue(forKey key: String) { defaults.removeObject(forKey: key) }
}

public final class InMemoryKeyValueStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    public init(_ values: [String: String] = [:]) {
        self.values = values
    }

    public func string(forKey key: String) -> String? { lock.synchronized { values[key] } }
    public func set(_ value: String, forKey key: String) { lock.synchronized { values[key] = value } }
    public func removeValue(forKey key: String) { _ = lock.synchronized { values.removeValue(forKey: key) } }
}

extension NSLock {
    // NSLocking.withLock needs iOS 16 / macOS 13; the package supports iOS 15 / macOS 12.
    package func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

import Foundation

/// One queued wire item plus the local bookkeeping the retry rules need.
public struct QueuedEvent: Codable, Sendable, Equatable {
    public var item: [String: JSONValue]
    /// Set once the item has been stripped and re-queued after 401 identity_token_invalid,
    /// so a second rejection drops it instead of looping.
    public var tokenRetried: Bool

    public init(item: [String: JSONValue], tokenRetried: Bool = false) {
        self.item = item
        self.tokenRetried = tokenRetried
    }

    var id: String { item["event_id"]?.stringValue ?? "" }
}

/// Ordered, capped event queue. While analytics consent is pending it lives in memory only;
/// once persistence is enabled every mutation rewrites the JSONL file so a crash or kill
/// loses at most the mutation in progress.
actor EventQueue {
    private let storage: QueueStorage?
    private let maxItems: Int
    private let onFailure: @Sendable (String) -> Void
    private var entries: [QueuedEvent] = []
    private(set) var isPersistent = false

    init(storage: QueueStorage?, maxItems: Int, onFailure: @escaping @Sendable (String) -> Void = { _ in }) {
        self.storage = storage
        self.maxItems = maxItems
        self.onFailure = onFailure
    }

    var count: Int { entries.count }

    func snapshot() -> [QueuedEvent] { entries }

    /// Loads what an earlier run persisted ahead of anything gathered in memory, then saves.
    func enablePersistence() {
        guard !isPersistent else { return }
        isPersistent = true
        entries = load() + entries
        trim()
        save()
    }

    /// Appends and drops the oldest items beyond the cap. Returns how many were dropped.
    @discardableResult
    func append(_ event: QueuedEvent) -> Int {
        entries.append(event)
        let dropped = trim()
        save()
        return dropped
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    func replace(_ updated: [QueuedEvent]) {
        let byId = Dictionary(updated.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        entries = entries.map { byId[$0.id] ?? $0 }
        save()
    }

    /// Empties memory and disk. `stopPersisting` is used when consent is denied.
    func clear(stopPersisting: Bool) {
        entries = []
        do { try storage?.remove() } catch { onFailure("queue remove failed: \(error)") }
        if stopPersisting { isPersistent = false }
    }

    @discardableResult
    private func trim() -> Int {
        let overflow = entries.count - maxItems
        guard overflow > 0 else { return 0 }
        entries.removeFirst(overflow)
        return overflow
    }

    private func load() -> [QueuedEvent] {
        guard let storage else { return [] }
        do {
            guard let data = try storage.read(), let text = String(data: data, encoding: .utf8) else { return [] }
            // A torn or corrupt line is skipped rather than discarding the whole queue.
            return text.split(separator: "\n").compactMap { line in
                try? JSONDecoder().decode(QueuedEvent.self, from: Data(line.utf8))
            }
        } catch {
            onFailure("queue read failed: \(error)")
            return []
        }
    }

    private func save() {
        guard isPersistent, let storage else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            let lines = try entries.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            try storage.write(Data((lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).utf8))
        } catch {
            onFailure("queue write failed: \(error)")
        }
    }
}

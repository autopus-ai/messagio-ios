import Foundation
import MsgmcpCDP

public enum PushReceiptEvent: String, Sendable, Codable {
    case delivered, opened, dismissed
}

/// One PCL03 receipt plus a local id used only to remove it from the queue once answered.
struct PushReceipt: Codable, Equatable, Sendable {
    var id: String
    var receiptToken: String
    var event: PushReceiptEvent
    var timestamp: String

    var wire: JSONValue {
        ["receipt_token": .string(receiptToken), "event": .string(event.rawValue), "timestamp": .string(timestamp)]
    }

    /// ^[A-Za-z0-9._~-]{1,512}$: a token outside it could only be refused, so it is never queued.
    static func isValidToken(_ token: String) -> Bool {
        let bytes = token.utf8
        return (1...512).contains(bytes.count) && bytes.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || "._~-".utf8.contains($0)
        }
    }
}

enum ReceiptBatch {
    static let maxItems = 100

    static func body(_ receipts: [PushReceipt], sentAt: String) -> JSONValue {
        ["receipts": .array(receipts.map(\.wire)), "sent_at": .string(sentAt)]
    }

    /// Port of validateReceiptBatch: the request-level code PCL03 answers for a body, or nil.
    static func validate(_ value: JSONValue) -> String? {
        let invalid = "validation_error"
        guard let body = value.objectValue, body.keys.allSatisfy({ $0 == "receipts" || $0 == "sent_at" }),
              case .array(let receipts)? = body["receipts"], !receipts.isEmpty,
              isTimestamp(body["sent_at"]) else { return invalid }
        if receipts.count > maxItems { return "batch_limit" }
        let valid = receipts.allSatisfy { entry in
            guard let receipt = entry.objectValue, receipt.count == 3,
                  let token = receipt["receipt_token"]?.stringValue, PushReceipt.isValidToken(token),
                  let event = receipt["event"]?.stringValue, PushReceiptEvent(rawValue: event) != nil else { return false }
            return isTimestamp(receipt["timestamp"])
        }
        return valid ? nil : invalid
    }

    private static func isTimestamp(_ value: JSONValue?) -> Bool {
        value?.stringValue.flatMap(Timestamp.parse) != nil
    }
}

/// Receipts waiting for PCL03, oldest first, persisted as JSONL so a kill loses nothing.
/// Receipts are delivery records, not analytics, so the analytics consent gate never holds them.
actor ReceiptQueue {
    static let maxItems = 500

    private let storage: QueueStorage?
    private let onFailure: @Sendable (String) -> Void
    private var entries: [PushReceipt] = []

    init(storage: QueueStorage?, onFailure: @escaping @Sendable (String) -> Void) {
        self.storage = storage
        self.onFailure = onFailure
        entries = Self.load(storage, onFailure: onFailure)
    }

    var count: Int { entries.count }

    func first(_ limit: Int) -> [PushReceipt] { Array(entries.prefix(limit)) }

    /// Appends and drops the oldest beyond the cap. Returns how many were dropped.
    @discardableResult
    func append(_ receipts: [PushReceipt]) -> Int {
        guard !receipts.isEmpty else { return 0 }
        entries.append(contentsOf: receipts)
        let overflow = max(0, entries.count - Self.maxItems)
        entries.removeFirst(overflow)
        save()
        return overflow
    }

    func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    private static func load(_ storage: QueueStorage?, onFailure: (String) -> Void) -> [PushReceipt] {
        do {
            guard let data = try storage?.read(), let text = String(data: data, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(PushReceipt.self, from: Data($0.utf8)) }
        } catch {
            onFailure("receipt queue read failed: \(error)")
            return []
        }
    }

    private func save() {
        guard let storage else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let lines = try entries.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
            try storage.write(Data((lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).utf8))
        } catch {
            onFailure("receipt queue write failed: \(error)")
        }
    }
}

/// Receipts the Notification Service Extension could not post, handed to the app through an
/// App Group directory. Each receipt is its own file, written atomically under a fresh name, so
/// concurrent extension processes and the app never need to coordinate on one file.
public struct ReceiptInbox: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `<App Group container>/Library/Application Support/msgmcp-push/inbox`, or nil when the
    /// group is not configured for this process.
    public static func appGroup(_ identifier: String) -> ReceiptInbox? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
            return nil
        }
        return ReceiptInbox(directory: container.appendingPathComponent(
            "Library/Application Support/msgmcp-push/inbox", isDirectory: true
        ))
    }

    func write(_ receipt: PushReceipt) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(receipt)
        try data.write(to: directory.appendingPathComponent("\(receipt.id).json"), options: [.atomic])
    }

    /// Reads and deletes every receipt file. A file that does not decode is deleted too.
    func drain() -> [PushReceipt] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var receipts: [PushReceipt] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url), let receipt = try? JSONDecoder().decode(PushReceipt.self, from: data) {
                receipts.append(receipt)
            }
            try? FileManager.default.removeItem(at: url)
        }
        return receipts
    }
}

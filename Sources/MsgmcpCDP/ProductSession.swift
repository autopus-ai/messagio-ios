import Foundation

enum ProductSignal: Sendable {
    case opened, backgrounded, screen(String), click(String)
}

/// In-memory only, owned by the CDPCore actor. Never observes UI or user input.
struct ProductSession {
    typealias Item = (event: String, properties: [String: JSONValue]?)
    private var lastActivity: Int64?
    private var lastScreen: String?
    private var foreground = false

    mutating func record(_ signal: ProductSignal, at now: Int64) -> [Item] {
        let expired = lastActivity.map { now < $0 || now - $0 >= 1_800_000 } ?? true
        let item: Item
        switch signal {
        case .opened:
            guard !foreground || expired else { return [] }
            lastScreen = nil
            item = ("app.opened", nil)
        case .screen(let key):
            guard Self.valid(key), expired || key != lastScreen else { return [] }
            lastScreen = key
            item = ("screen.viewed", ["screen_key": .string(key)])
        case .click(let key):
            guard Self.valid(key) else { return [] }
            if expired { lastScreen = nil }
            item = ("element.clicked", ["element_key": .string(key)])
        case .backgrounded:
            guard foreground else { return [] }
            foreground = false
            lastScreen = nil
            return [("app.backgrounded", nil)]
        }
        foreground = true
        lastActivity = now
        return expired ? [("session.started", nil), item] : [item]
    }

    private static func valid(_ key: String) -> Bool {
        key.utf8.count <= 64 && !key.contains(":") &&
            ItemRules.isValidEventName(key.replacingOccurrences(of: "-", with: "_"))
    }
}

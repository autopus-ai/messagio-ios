import Foundation
import Security

/// Holds the server-issued identity token. It proves who the user is to the ingest API, so it
/// belongs in the Keychain rather than UserDefaults.
public protocol SecureTokenStore: Sendable {
    func readToken() throws -> String?
    func writeToken(_ token: String) throws
    func deleteToken() throws
}

public struct KeychainError: Error, Equatable {
    public let status: OSStatus
}

/// Generic-password Keychain item, readable after first unlock and never migrated to another
/// device (a token restored onto new hardware would describe a session that never ran there).
public struct KeychainTokenStore: SecureTokenStore {
    private let service: String
    private let account: String

    public init(service: String = "com.msgmcp.cdp", account: String = "identity_token") {
        self.service = service
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public func readToken() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    public func writeToken(_ token: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        let added = SecItemAdd(baseQuery.merging(attributes) { _, new in new } as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
    }

    public func deleteToken() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// In-memory store for tests and for apps that do not want the token to outlive the process.
public final class InMemoryTokenStore: SecureTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init(token: String? = nil) {
        self.token = token
    }

    public func readToken() throws -> String? { lock.synchronized { token } }
    public func writeToken(_ token: String) throws { lock.synchronized { self.token = token } }
    public func deleteToken() throws { lock.synchronized { token = nil } }
}

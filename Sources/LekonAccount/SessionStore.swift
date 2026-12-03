import Foundation
import Security

/// Where the signed-in session lives between launches. Only the app uses it; the MCP helper never reads it (sync.md §4).
public protocol SessionStore: Sendable {
    func load() throws -> AuthSession?
    func save(_ session: AuthSession) throws
    func remove() throws
}

/// The session as one generic password item: this device only, never synchronized to iCloud Keychain. On the Mac it lives in the login
/// keychain, which never syncs (the data protection keychain needs a provisioning-profile entitlement that ad hoc and Developer ID builds lack);
/// the accessibility class applies on the iPhone. `service` names the app (and an e2e
/// instance), `account` names the project, so a debug build pointed at the local stack never touches a release build's session.
public struct KeychainSessionStore: SessionStore {
    public let service: String
    public let account: String

    public init(service: String, account: String) { self.service = service; self.account = account }

    /// `<bundle id>.sync-session`, with the project URL as the account.
    public init(bundleIdentifier: String, instance: String? = nil, configuration: AccountConfiguration) {
        let base = "\(bundleIdentifier).sync-session"
        self.init(service: instance.map { "\(base).\($0)" } ?? base, account: configuration.projectURL.absoluteString)
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: kCFBooleanFalse!]
    }

    public func load() throws -> AuthSession? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AccountError.keychain(status) }
        // An item Lekon cannot read is no session; it is replaced at the next sign-in.
        return try? JSONDecoder().decode(AuthSession.self, from: data)
    }

    public func save(_ session: AuthSession) throws {
        let data = try JSONEncoder().encode(session)
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw AccountError.keychain(update) }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Lekon sync session"
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw AccountError.keychain(status) }
    }

    public func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AccountError.keychain(status) }
    }
}

/// A session kept in memory, for tests and previews.
public final class MemorySessionStore: SessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private var session: AuthSession?
    public init(_ session: AuthSession? = nil) { self.session = session }
    public func load() throws -> AuthSession? { lock.withLock { session } }
    public func save(_ session: AuthSession) throws { lock.withLock { self.session = session } }
    public func remove() throws { lock.withLock { session = nil } }
}

import Foundation
import os
import Security

/// Secrets in the Keychain (API keys, tokens, passwords), as generic passwords under one service, one item per
/// account. `Keychain.inMemory(service:)` keeps them in memory instead, for tests and test runs that must never touch
/// the person's Keychain. Safe from any thread.
///
/// ```swift
/// let keychain = Keychain(service: "com.example.app")
/// try keychain.set(token, for: "steam")     // nil or "" removes it
/// let token = keychain.string(for: "steam")
/// ```
public struct Keychain: Sendable, Equatable {
    /// When the item can be read (`kSecAttrAccessible`). Nil leaves the system's default (when unlocked).
    public enum Accessible: Sendable, Equatable {
        case whenUnlocked, whenUnlockedThisDeviceOnly
        /// For a background sync that runs while the screen is locked.
        case afterFirstUnlock, afterFirstUnlockThisDeviceOnly

        var value: CFString {
            switch self {
            case .whenUnlocked: kSecAttrAccessibleWhenUnlocked
            case .whenUnlockedThisDeviceOnly: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            case .afterFirstUnlock: kSecAttrAccessibleAfterFirstUnlock
            case .afterFirstUnlockThisDeviceOnly: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
        }
    }

    /// The Keychain said no; `status` is its OSStatus.
    public struct Failure: Error, LocalizedError, Equatable, Sendable {
        public let status: OSStatus
        /// The Keychain is locked (or the device hasn't been unlocked since it started): the secret may be there, but
        /// can't be read now (`errSecInteractionNotAllowed`). Try again once unlocked; don't treat it as missing.
        public var isLocked: Bool { status == errSecInteractionNotAllowed }
        public var errorDescription: String? {
            if let message = SecCopyErrorMessageString(status, nil) as String?, !message.isEmpty {
                return message
            }
            return "Keychain error \(status)"
        }
    }

    public let service: String
    /// The name Keychain Access shows (`kSecAttrLabel`); nil shows the service.
    public var label: String?
    public var accessible: Accessible?
    /// Shared through iCloud Keychain. Needs the data protection keychain, so an app signed with a team.
    public var synchronizable: Bool
    /// A keychain access group shared by several apps of one team; on the Mac it uses the data protection keychain.
    public var accessGroup: String?
    private let inMemory: Bool

    public init(service: String, label: String? = nil, accessible: Accessible? = nil, synchronizable: Bool = false,
                accessGroup: String? = nil) {
        self.service = service
        self.label = label
        self.accessible = accessible
        self.synchronizable = synchronizable
        self.accessGroup = accessGroup
        self.inMemory = false
    }

    private init(memoryService: String) {
        service = memoryService
        synchronizable = false
        inMemory = true
    }

    /// The same calls on a store in memory, shared by every `Keychain` of that service in this process.
    public static func inMemory(service: String) -> Keychain { Keychain(memoryService: service) }

    /// Returns an in-memory keychain during test runs (when `APP_STORE` points inside `/tmp`), and the real Keychain
    /// otherwise.
    public static func forCurrentRun(
        service: String,
        label: String? = nil,
        accessible: Accessible? = nil,
        synchronizable: Bool = false,
        accessGroup: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Keychain {
        if isTestRun(environment: environment) {
            return .inMemory(service: service)
        }
        return Keychain(service: service, label: label, accessible: accessible,
                        synchronizable: synchronizable, accessGroup: accessGroup)
    }

    static func isTestRun(environment: [String: String]) -> Bool {
        guard let store = environment["APP_STORE"], !store.isEmpty else { return false }
        let resolved = URL(filePath: store).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        return resolved == "/tmp" || resolved.hasPrefix("/tmp/")
            || resolved == "/private/tmp" || resolved.hasPrefix("/private/tmp/")
    }

    // MARK: Strings

    /// The secret as text, nil when there is none (or the Keychain is locked or said no: `readString(for:)` tells).
    public func string(for account: String?) -> String? {
        data(for: account).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Stores `value`, replacing the old one. Nil or an empty string removes the item.
    public func set(_ value: String?, for account: String?) throws {
        guard let value, !value.isEmpty else { return try removeItem(account) }
        try set(Data(value.utf8), for: account)
    }

    // MARK: Data

    /// The secret as text, nil when there is none. Throws `Failure` when the Keychain can't say: locked
    /// (`isLocked`), a prompt the person cancelled, or another error.
    public func readString(for account: String?) throws(Failure) -> String? {
        try readData(for: account).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The secret's bytes, nil when there is none (or the Keychain is locked or said no: `readData(for:)` tells).
    public func data(for account: String?) -> Data? {
        try? readData(for: account)
    }

    /// The secret's bytes, nil when there is none. Throws `Failure` when the Keychain can't say: locked
    /// (`isLocked`, such as a background task before the first unlock), a prompt the person cancelled, or another error,
    /// so an app doesn't take a locked Keychain for a missing secret and ask for it again or write over it.
    public func readData(for account: String?) throws(Failure) -> Data? {
        if inMemory { return Self.memory.withLock { $0[service]?[account ?? ""] } }
        var search = query(account)
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        return try Self.found(status: status, result: result)
    }

    /// What a search answered: the data, nil for no item, or the failure.
    static func found(status: OSStatus, result: CFTypeRef?) throws(Failure) -> Data? {
        switch status {
        case errSecSuccess: return result as? Data
        case errSecItemNotFound: return nil
        default: throw Failure(status: status)
        }
    }

    /// Stores `data`, replacing the old one and keeping the item (so its access list stays). Nil removes the item.
    public func set(_ data: Data?, for account: String?) throws {
        guard let data else { return try removeItem(account) }
        if inMemory { Self.memory.withLock { $0[service, default: [:]][account ?? ""] = data }; return }
        let search = query(account)
        var changes = attributes
        changes[kSecValueData as String] = data
        let status = SecItemUpdate(search as CFDictionary, changes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Failure(status: status) }
        var item = search.merging(changes) { _, new in new }
        item[kSecValueData as String] = data
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecSuccess { return }
        // Handle Update -> Add TOCTOU race if another caller inserted the item concurrently.
        if added == errSecDuplicateItem {
            let retried = SecItemUpdate(search as CFDictionary, changes as CFDictionary)
            guard retried == errSecSuccess else { throw Failure(status: retried) }
            return
        }
        throw Failure(status: added)
    }

    // MARK: Items

    /// True when there is a secret for the account, without decrypting its secret payload.
    public func contains(_ account: String?) -> Bool {
        if inMemory { return Self.memory.withLock { $0[service]?[account ?? ""] != nil } }
        var search = query(account)
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(search as CFDictionary, nil) == errSecSuccess
    }

    /// Lists every account name stored under `service`, sorted, without decrypting secret payloads.
    public func accounts() throws(Failure) -> [String] {
        if inMemory {
            return Self.memory.withLock { Array(($0[service] ?? [:]).keys).sorted() }
        }
        var search = serviceQuery()
        search[kSecReturnAttributes as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        switch status {
        case errSecItemNotFound:
            return []
        case errSecSuccess:
            let items = result as? [[String: Any]] ?? []
            let names = items.compactMap { $0[kSecAttrAccount as String] as? String }
            return Array(Set(names)).sorted()
        default:
            throw Failure(status: status)
        }
    }

    /// Removes the account's secret; nothing happens when there is none. A nil account removes every item of the service.
    public func remove(_ account: String?) throws {
        if inMemory {
            Self.memory.withLock { store in
                if let account { store[service]?[account] = nil } else { store[service] = nil }
            }
            return
        }
        let search = account == nil ? serviceQuery() : query(account)
        // The Mac's login keychain deletes one matching item per call.
        for _ in 0..<10_000 {
            let status = SecItemDelete(search as CFDictionary)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw Failure(status: status) }
        }
    }

    /// Removes only the single item for `account` (binding `nil` to `""`, never wiping other named accounts).
    private func removeItem(_ account: String?) throws {
        if inMemory {
            Self.memory.withLock { $0[service]?[account ?? ""] = nil }
            return
        }
        let search = query(account)
        for _ in 0..<10_000 {
            let status = SecItemDelete(search as CFDictionary)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw Failure(status: status) }
        }
    }

    /// Moves a secret saved under another service (an app's old name) to this one. True when there was one.
    /// Throws `Failure` if reading the old Keychain fails (for example, while locked).
    /// Reading another app's item can make macOS ask the person; an app tries it once.
    @discardableResult
    public func adopt(_ account: String?, from old: Keychain) throws -> Bool {
        guard let data = try old.readData(for: account) else { return false }
        try set(data, for: account)
        try? old.removeItem(account)
        return true
    }

    // MARK: Queries

    /// What finds all items under this service (no account filter), for listing or wiping the service.
    func serviceQuery() -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if synchronizable { query[kSecAttrSynchronizable as String] = true }
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
            #if os(macOS)
            query[kSecUseDataProtectionKeychain as String] = true
            #endif
        }
        #if os(macOS)
        if synchronizable { query[kSecUseDataProtectionKeychain as String] = true }
        #endif
        return query
    }

    /// What finds one item: class, service, account (`nil` binds to `""` so named accounts are never clobbered),
    /// and where it lives.
    func query(_ account: String?) -> [String: Any] {
        var query = serviceQuery()
        query[kSecAttrAccount as String] = account ?? ""
        return query
    }

    /// What is written with the secret.
    var attributes: [String: Any] {
        var attributes: [String: Any] = [:]
        if let label { attributes[kSecAttrLabel as String] = label }
        if let accessible { attributes[kSecAttrAccessible as String] = accessible.value }
        return attributes
    }

    private static let memory = OSAllocatedUnfairLock(initialState: [String: [String: Data]]())

    public static func == (a: Keychain, b: Keychain) -> Bool {
        a.service == b.service && a.label == b.label && a.accessible == b.accessible && a.synchronizable == b.synchronizable
            && a.accessGroup == b.accessGroup && a.inMemory == b.inMemory
    }
}

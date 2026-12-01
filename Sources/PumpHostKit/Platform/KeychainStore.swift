import Foundation

#if canImport(Security)
import Security

/// Why a keychain operation did not do what it said.
public enum KeychainError: Error, Hashable, Sendable, CustomStringConvertible {
    /// The raw `OSStatus`, kept so a caller can tell `errSecMissingEntitlement`
    /// from a real failure.
    case status(OSStatus)
    /// The write was accepted but the value did not come back. A store that
    /// can do this cannot hold a replay counter.
    case notDurable(String)
    case unexpectedType

    public var description: String {
        switch self {
        case let .status(code):
            let message = SecCopyErrorMessageString(code, nil) as String? ?? "unknown"
            return "keychain error \(code): \(message)"
        case let .notDurable(key):
            return "keychain did not read back the value just written to \(key)"
        case .unexpectedType:
            return "keychain returned something that was not data"
        }
    }

    /// True when the process simply is not allowed to use the data-protection
    /// keychain — an unsigned test binary, typically, rather than a fault in
    /// the code under it.
    public var isEntitlementProblem: Bool {
        guard case let .status(code) = self else { return false }
        return code == errSecMissingEntitlement || code == -34018 || code == errSecNotAvailable
    }
}

/// Thin wrapper over `SecItem*` for generic-password items.
///
/// Everything goes in the data-protection keychain: it is the only one that
/// honours `kSecAttrAccessible`, and the accessibility is the whole point here.
/// Items are never synchronisable, so nothing in this store rides iCloud.
struct KeychainItems: Sendable {
    let service: String
    /// Off only in tests that have to use the file-based keychain.
    let useDataProtectionKeychain: Bool

    private func baseQuery(_ account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
        if useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    func read(_ account: String) throws -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { throw KeychainError.unexpectedType }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.status(status)
        }
    }

    /// Writes, and only returns once the value is in the keychain.
    ///
    /// `SecItemAdd`/`SecItemUpdate` commit before they return, so there is no
    /// flush to wait on — but `verify` reads the value straight back anyway,
    /// because a monotonic counter that quietly kept its old value is a
    /// replayed nonce at the pump.
    func write(
        _ bytes: Data,
        account: String,
        accessible: CFString,
        verify: Bool
    ) throws {
        let data = bytes
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible
        ]
        var status = SecItemUpdate(baseQuery(account) as CFDictionary, update as CFDictionary)

        if status == errSecItemNotFound {
            var insert = baseQuery(account)
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = accessible
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.status(status) }

        guard verify else { return }
        guard let written = try read(account), written == bytes else {
            throw KeychainError.notDurable(account)
        }
    }

    func delete(_ account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.status(status)
        }
    }
}

/// A `SecureStore` backed by the keychain.
///
/// ## What each class gets
///
/// - `.secret` — `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. The
///   engine has to read session keys while the phone is locked in a pocket, so
///   `WhenUnlocked` is not an option; `ThisDeviceOnly` keeps the material off
///   backups and out of a restore onto another handset.
/// - `.monotonic` — the same accessibility, and for a sharper reason: a replay
///   counter restored from a backup is a counter that went backwards. On top
///   of that, every write is read back before `store` returns, and a mismatch
///   throws. This store never reports success for a write it cannot see.
/// - `.plain` — `kSecAttrAccessibleAfterFirstUnlock`, an ordinary item.
///
/// ## Namespacing
///
/// Slots are per device, not per app: two pumps paired to the same phone each
/// need their own `session`. The namespace handed in at init becomes part of
/// the keychain service, so instances cannot read each other's slots.
public struct KeychainStore: SecureStore {
    public let namespace: String
    /// False only where the data-protection keychain is unavailable — an
    /// unsigned macOS test process. On device this is always true, and it is
    /// what makes `kSecAttrAccessible` mean anything.
    public let usesDataProtectionKeychain: Bool
    private let items: KeychainItems

    /// - Parameters:
    ///   - namespace: one per device or engine instance; typically the pump
    ///     serial or the paired peripheral's identifier.
    ///   - useDataProtectionKeychain: leave this on. It exists so a macOS test
    ///     process without the entitlement can still exercise the code.
    public init(namespace: String, useDataProtectionKeychain: Bool = true) {
        self.namespace = namespace
        usesDataProtectionKeychain = useDataProtectionKeychain
        items = KeychainItems(
            service: Self.service(for: namespace),
            useDataProtectionKeychain: useDataProtectionKeychain
        )
    }

    static func service(for namespace: String) -> String {
        "org.nightscout.PumpHostKit.\(namespace)"
    }

    /// The stable string a slot is filed under.
    ///
    /// `Slot` is an enum, and `.driver(index:)` carries a payload, so the key
    /// has to be spelled out rather than derived — a reordered enum must not
    /// silently rename a slot that already holds a counter. `.unrecognized`
    /// is a slot from a driver newer than these bindings; it gets a key of
    /// its own rather than colliding with a real one.
    static func key(for slot: Slot) -> String {
        switch slot {
        case .session: return "session"
        case .pendingSession: return "pendingSession"
        case .counters: return "counters"
        case .nonceState: return "nonceState"
        case let .driver(index): return "driver.\(index)"
        case let .unrecognized(detail): return "unrecognized.\(detail)"
        }
    }

    static func accessibility(for klass: Class) -> CFString {
        switch klass {
        case .secret, .monotonic:
            // Readable while locked, but never off this device and never in a
            // backup.
            return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        case .plain, .unrecognized:
            // An unknown class is treated as the strictest ordinary one: an
            // item this host cannot classify does not get weaker protection.
            return kSecAttrAccessibleAfterFirstUnlock
        }
    }

    public func store(_ bytes: Data, slot: Slot, class klass: Class) async throws {
        try items.write(
            bytes,
            account: Self.key(for: slot),
            accessible: Self.accessibility(for: klass),
            // A rollback on a counter is a safety failure, so this one is
            // confirmed rather than assumed.
            verify: klass == .monotonic
        )
    }

    public func load(slot: Slot) async throws -> Data? {
        try items.read(Self.key(for: slot))
    }

    public func erase(slot: Slot) async throws {
        try items.delete(Self.key(for: slot))
    }

    /// Remove every slot this namespace owns. For unpairing.
    public func eraseAll(declaredIn info: DriverInfo) throws {
        for declaration in info.slots {
            try items.delete(Self.key(for: declaration.slot))
        }
    }
}

#endif

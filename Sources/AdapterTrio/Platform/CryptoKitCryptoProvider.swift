import Foundation

#if canImport(CryptoKit)
import CryptoKit

#if canImport(Security)
import Security
#endif

// MARK: - Where the host's own keys live

/// Storage for the keys the host holds on its own behalf: the AES key that
/// wraps everything the engine asks to be wrapped, and the X25519 private
/// keys a `KeyRef` names.
public protocol CryptoKeyStore: Sendable {
    /// The key filed under `name`, generating `byteCount` cryptographically
    /// secure bytes and storing them the first time it is asked.
    func loadOrCreate(name: String, byteCount: Int) throws -> Data

    /// File `bytes` under `name`, replacing whatever was there.
    func importKey(_ bytes: Data, name: String) throws

    func erase(name: String) throws

    /// Whether `name` is already held, without reading it.
    func contains(name: String) -> Bool

    /// What is known to protect these keys at rest.
    var protection: HostKeyProtection { get }
}

/// Cryptographically secure bytes.
func secureRandomBytes(_ count: Int) -> [UInt8] {
    guard count > 0 else { return [] }
    var bytes = [UInt8](repeating: 0, count: count)
    #if canImport(Security)
    let status = bytes.withUnsafeMutableBytes { buffer in
        SecRandomCopyBytes(kSecRandomDefault, count, buffer.baseAddress!)
    }
    if status == errSecSuccess { return bytes }
    #endif
    var generator = SystemRandomNumberGenerator()
    for index in bytes.indices {
        bytes[index] = UInt8.random(in: UInt8.min ... UInt8.max, using: &generator)
    }
    return bytes
}

#if canImport(Security)
/// The real one: host keys in the data-protection keychain, readable while
/// locked and never leaving the device.
public struct KeychainKeyStore: CryptoKeyStore {
    private let items: KeychainItems
    private let lock = NSLock()
    public let protection: HostKeyProtection

    /// The account the Secure Enclave handle is filed under.
    static let enclaveHandleName = "enclave.p256.handle"

    #if canImport(CryptoKit) && !os(watchOS)
    private let sealer: SecureEnclaveSealer?
    #endif

    /// - Parameter useSecureEnclave: on by default. Off only for a test that
    /// wants the plain-keychain path on a machine that has an enclave.
    public init(
        namespace: String,
        useDataProtectionKeychain: Bool = true,
        useSecureEnclave: Bool = true
    ) {
        let items = KeychainItems(
            service: KeychainStore.service(for: namespace) + ".keys",
            useDataProtectionKeychain: useDataProtectionKeychain
        )
        self.items = items

        #if canImport(CryptoKit) && !os(watchOS)
        let sealer = useSecureEnclave
            ? SecureEnclaveSealer.resolve(items: items, account: Self.enclaveHandleName)
            : nil
        self.sealer = sealer
        if sealer != nil {
            protection = .secureEnclaveSealed
        } else {
            protection = useDataProtectionKeychain ? .dataProtectionKeychain : .fileKeychain
        }
        #else
        protection = useDataProtectionKeychain ? .dataProtectionKeychain : .fileKeychain
        #endif
    }

    public func loadOrCreate(name: String, byteCount: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if let existing = try items.read(name) {
            let opened = try unseal(existing)
            guard opened.count == byteCount else { throw KeychainError.unexpectedType }
            return opened
        }
        let fresh = Data(secureRandomBytes(byteCount))
        try write(fresh, name: name)
        return fresh
    }

    public func importKey(_ bytes: Data, name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try write(bytes, name: name)
    }

    public func contains(name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ((try? items.read(name)) ?? nil) != nil
    }

    public func erase(name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try items.delete(name)
    }

    private func write(_ bytes: Data, name: String) throws {
        let stored = try seal(bytes)
        try items.write(
            stored,
            account: name,
            // The engine runs while the phone is locked, so these must be
            // readable then — and they must never ride a backup.
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            // Losing a host key loses everything under it, so this is
            // confirmed, not assumed.
            verify: true
        )
    }

    private func seal(_ bytes: Data) throws -> Data {
        #if canImport(CryptoKit) && !os(watchOS)
        if let sealer { return try sealer.seal(bytes) }
        #endif
        return bytes
    }

    private func unseal(_ stored: Data) throws -> Data {
        #if canImport(CryptoKit) && !os(watchOS)
        if let sealer, SecureEnclaveSealer.isSealed(stored) { return try sealer.open(stored) }
        #endif
        return stored
    }
}
#endif

/// Keys in memory, for tests.
public final class InMemoryCryptoKeyStore: CryptoKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [String: Data]

    public let protection: HostKeyProtection = .memoryOnly

    public init(keys: [String: Data] = [:]) { self.keys = keys }

    /// Seed a known key, so a test can check against a published vector.
    public func preload(_ bytes: Data, name: String) {
        lock.withLock { keys[name] = bytes }
    }

    public func loadOrCreate(name: String, byteCount: Int) throws -> Data {
        lock.withLock {
            if let existing = keys[name] { return existing }
            let fresh = Data(secureRandomBytes(byteCount))
            keys[name] = fresh
            return fresh
        }
    }

    public func importKey(_ bytes: Data, name: String) throws {
        lock.withLock { keys[name] = bytes }
    }

    public func contains(name: String) -> Bool {
        lock.withLock { keys[name] != nil }
    }

    public func erase(name: String) throws {
        lock.withLock { keys[name] = nil }
    }
}

/// Overwrite a scratch buffer we are done with.
func zero(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { buffer in
        guard let base = buffer.baseAddress else { return }
        memset_s(base, buffer.count, 0, buffer.count)
    }
}

// MARK: - The provider

public enum CryptoProviderError: Error, Hashable, Sendable, CustomStringConvertible {
    /// X25519 takes a 32-byte public key and nothing else.
    case badPeerPublicKey(count: Int)
    case malformedCiphertext
    /// A private key offered for import that X25519 cannot use.
    case badPrivateKey

    public var description: String {
        switch self {
        case let .badPeerPublicKey(count):
            return "peer public key was \(count) bytes, X25519 needs 32"
        case .malformedCiphertext:
            return "wrapped blob is not an AES-GCM box this host produced"
        case .badPrivateKey:
            return "that is not a key this host can use"
        }
    }
}

/// The real `CryptoProvider`: AES-GCM for wrapping, X25519 for agreement, and
/// a CSPRNG for randomness.
public struct CryptoKitCryptoProvider: CryptoProvider {
    /// The account the AES wrapping key is filed under.
    static let wrappingKeyName = "wrap.aes256"
    private static let wrappingKeyBytes = 32
    private static let agreementKeyBytes = 32

    private let keys: any CryptoKeyStore

    public init(keys: any CryptoKeyStore) {
        self.keys = keys
    }

    #if canImport(Security)
    /// Keys in the keychain under `namespace`, which should match the
    /// `KeychainStore` namespace for the same device.
    public init(
        namespace: String,
        useDataProtectionKeychain: Bool = true,
        useSecureEnclave: Bool = true
    ) {
        self.init(keys: KeychainKeyStore(
            namespace: namespace,
            useDataProtectionKeychain: useDataProtectionKeychain,
            useSecureEnclave: useSecureEnclave
        ))
    }
    #endif

    // MARK: Wrapping

    /// AES-256-GCM.
    public func wrap(_ plaintext: SecretBytes) async throws -> Data {
        let key = try wrappingKey()
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else { throw CryptoProviderError.malformedCiphertext }
        return combined
    }

    public func unwrap(_ wrapped: Data) async throws -> SecretBytes {
        let key = try wrappingKey()
        guard let box = try? AES.GCM.SealedBox(combined: wrapped) else {
            throw CryptoProviderError.malformedCiphertext
        }
        // A tampered or foreign blob fails authentication here, which is the
        // point of GCM: `unwrap` never returns bytes this host did not wrap.
        return try AES.GCM.open(box, using: key)
    }

    private func wrappingKey() throws -> SymmetricKey {
        SymmetricKey(data: try keys.loadOrCreate(name: Self.wrappingKeyName, byteCount: Self.wrappingKeyBytes))
    }

    // MARK: Agreement

    /// X25519 against the pump's public key, using the host private key that
    /// `key` names.
    public func keyAgree(key: String, peerPublic: Data) async throws -> SecretBytes {
        guard peerPublic.count == 32 else {
            throw CryptoProviderError.badPeerPublicKey(count: peerPublic.count)
        }
        let privateKey = try agreementKey(key)
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        // The raw agreement output, not a derived key: deriving is the
        // engine's job, and it knows the protocol's salt and info.
        return shared.withUnsafeBytes { Data($0) }
    }

    /// The host's public key for `ref`, to send to the pump during pairing.
    public func publicKey(for ref: String) throws -> Data {
        try agreementKey(ref).publicKey.rawRepresentation
    }

    /// What protects the private halves this provider holds.
    public var keyProtection: HostKeyProtection { keys.protection }

    /// Whether a private key is already held for `ref`, without creating one.
    public func hasKey(for ref: String) -> Bool {
        keys.contains(name: Self.agreementKeyName(ref))
    }

    /// File a private key that came from somewhere else — a server key the
    /// user imported — under `ref`, so `keyAgree(key: ref, …)` uses it.
    public func importAgreementKey(_ privateKey: Data, for ref: String) throws {
        guard privateKey.count == Self.agreementKeyBytes else {
            throw CryptoProviderError.badPrivateKey
        }
        guard privateKey.contains(where: { $0 != 0 }) else { throw CryptoProviderError.badPrivateKey }
        guard (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)) != nil else {
            throw CryptoProviderError.badPrivateKey
        }
        try keys.importKey(privateKey, name: Self.agreementKeyName(ref))
    }

    public func eraseKey(_ ref: String) throws {
        try keys.erase(name: Self.agreementKeyName(ref))
    }

    /// `Action.keyAgree` names a host-held key with a plain string, so the
    /// namespacing is the host's to impose.
    static func agreementKeyName(_ ref: String) -> String { "x25519.\(ref)" }

    private func agreementKey(_ ref: String) throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keys.loadOrCreate(
            name: Self.agreementKeyName(ref),
            byteCount: Self.agreementKeyBytes
        ))
    }

    // MARK: Randomness

    /// Cryptographically secure bytes.
    public func random(length: Int) -> Data {
        Data(secureRandomBytes(length))
    }
}

#endif

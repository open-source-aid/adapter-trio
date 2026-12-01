import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

#if canImport(Security)
import Security
#endif

// What actually protects a host-held private key on this device — stated
// precisely, because the answer is not the one people expect.

/// What is known to protect a host-held private key at rest.
public enum HostKeyProtection: Sendable, Hashable, CustomStringConvertible {
    /// Data-protection keychain, `AfterFirstUnlockThisDeviceOnly`, not
    /// synchronisable — **and** the stored bytes are sealed under a
    /// non-extractable Secure Enclave P-256 key that exists only on this
    /// device.
    case secureEnclaveSealed

    /// Data-protection keychain, `AfterFirstUnlockThisDeviceOnly`, not
    /// synchronisable.
    case dataProtectionKeychain

    /// The macOS file keychain, which does not honour `kSecAttrAccessible`.
    case fileKeychain

    /// Process memory, lost at exit.
    case memoryOnly

    /// Whether the key is bound to this one device and kept off every backup.
    public var isDeviceBound: Bool {
        switch self {
        case .secureEnclaveSealed, .dataProtectionKeychain: return true
        case .fileKeychain, .memoryOnly: return false
        }
    }

    public var description: String {
        switch self {
        case .secureEnclaveSealed:
            return """
            Sealed under a key held in this device's Secure Enclave, inside a keychain item that \
            is readable after the first unlock, never leaves this device and is never backed up. \
            The private key itself is X25519, which no Secure Enclave can hold.
            """
        case .dataProtectionKeychain:
            return """
            In this device's keychain, readable after the first unlock, never leaving this device \
            and never backed up. No Secure Enclave was available to seal it with.
            """
        case .fileKeychain:
            return "In a macOS file keychain, which gives no data protection. Development only."
        case .memoryOnly:
            return "In memory only, and lost when the app stops. Tests only."
        }
    }
}

#if canImport(CryptoKit) && canImport(Security) && !os(watchOS)

/// The Secure Enclave half of the above: a P-256 key the enclave holds, used
/// to seal and open the bytes a keychain item carries.
struct SecureEnclaveSealer: Sendable {
    private let key: SecureEnclave.P256.KeyAgreement.PrivateKey
    /// Marks a sealed value, so a store that gained an enclave after writing
    /// plain items can still tell the two apart.
    static let marker: UInt8 = 0x01
    private static let ephemeralPublicBytes = 65 // X9.63 uncompressed P-256

    /// Loads the enclave key for `items`, creating it the first time.
    static func resolve(items: KeychainItems, account: String) -> SecureEnclaveSealer? {
        guard SecureEnclave.isAvailable else { return nil }

        if let handle = (try? items.read(account)) ?? nil {
            if let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: handle) {
                return SecureEnclaveSealer(key: key)
            }
            // A handle this enclave will not honour is not something to work
            // around: replacing it would silently orphan every key sealed
            // under it.
            return nil
        }

        // No biometry, no device-passcode requirement: see the note above on
        // why a locked phone must still be able to drive the pump.
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            .privateKeyUsage,
            &error
        ) else { return nil }

        guard let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access) else {
            return nil
        }
        do {
            try items.write(
                key.dataRepresentation,
                account: account,
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                // Losing this handle loses every key sealed under it, so the
                // write is confirmed rather than assumed.
                verify: true
            )
        } catch {
            return nil
        }
        return SecureEnclaveSealer(key: key)
    }

    /// `0x01 ‖ ephemeral public key ‖ AES-GCM box`.
    func seal(_ plaintext: Data) throws -> Data {
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: key.publicKey)
        let aes = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(),
            sharedInfo: Data("PumpHostKit.enclave-seal.v1".utf8),
            outputByteCount: 32
        )
        let box = try AES.GCM.seal(plaintext, using: aes)
        guard let combined = box.combined else { throw CryptoProviderError.malformedCiphertext }
        var out = Data([Self.marker])
        out.append(ephemeral.publicKey.x963Representation)
        out.append(combined)
        return out
    }

    func open(_ sealed: Data) throws -> Data {
        guard sealed.count > 1 + Self.ephemeralPublicBytes, sealed[sealed.startIndex] == Self.marker else {
            throw CryptoProviderError.malformedCiphertext
        }
        let publicStart = sealed.index(after: sealed.startIndex)
        let boxStart = sealed.index(publicStart, offsetBy: Self.ephemeralPublicBytes)
        let ephemeralPublic = try P256.KeyAgreement.PublicKey(
            x963Representation: sealed[publicStart ..< boxStart]
        )
        let shared = try key.sharedSecretFromKeyAgreement(with: ephemeralPublic)
        let aes = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(),
            sharedInfo: Data("PumpHostKit.enclave-seal.v1".utf8),
            outputByteCount: 32
        )
        let box = try AES.GCM.SealedBox(combined: sealed[boxStart...])
        return try AES.GCM.open(box, using: aes)
    }

    /// True when `stored` is one of ours rather than a plain key written
    /// before this device had an enclave.
    static func isSealed(_ stored: Data) -> Bool {
        stored.count > 1 + ephemeralPublicBytes && stored[stored.startIndex] == marker
    }
}

#endif

import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

#if canImport(Security)
import Security
#endif

// What actually protects a host-held private key on this device — stated
// precisely, because the answer is not the one people expect.
//
// ## The constraint nobody can design around
//
// The Secure Enclave generates and holds **NIST P-256** keys and nothing else.
// There is no Curve25519 in it, at any iOS version, in any API. An X25519
// private key therefore *cannot* live in the Secure Enclave, and any code that
// claims it does is either using P-256 instead or is wrong.
//
// `pump-ypso`'s key exchange is X25519. That is the pump's protocol, not a
// choice this host gets to make. So the honest question is not "Secure Enclave
// or keychain" — it is "given that the 32 bytes must exist in this process's
// address space to do an X25519 agreement, what is the strongest thing that
// can protect them *at rest*".
//
// ## What this host does about it
//
// Two layers, and the API says which of them it got:
//
// 1. **The keychain item.** Always. `kSecClassGenericPassword` in the
//    data-protection keychain, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
//    `kSecAttrSynchronizable = false`. That is: encrypted under a key derived
//    from the device UID and the passcode, unreadable before the first unlock
//    after a boot, **never** in an iCloud or iTunes backup, never restored onto
//    another handset, and gone when the app is deleted.
//
//    `AfterFirstUnlock` rather than `WhenUnlocked` is deliberate and is the one
//    place this host trades protection for function: the pump engine runs with
//    the phone locked in a pocket, and a basal rate that stops when the screen
//    turns off is a safety failure, not a security win.
//
// 2. **A Secure Enclave seal over the item's contents**, where the platform
//    gives one. The 32 bytes written into that item are not the private key —
//    they are an AES-256-GCM box whose key comes from an ECDH between a
//    P-256 key *inside* the Secure Enclave and a freshly generated ephemeral
//    P-256 public key stored beside the box. The enclave key is created with
//    `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and
//    `.privateKeyUsage`, is non-extractable by construction, and exists only
//    on this one device's enclave.
//
//    What that buys: a keychain item lifted off the device — a backup that
//    should not have included it, a filesystem image, a bug in another
//    component — is useless, because the enclave key cannot leave the enclave
//    and cannot be recreated. What it does **not** buy: protection against
//    code running inside this app on this device while unlocked. Nothing can
//    buy that for an X25519 key, because the agreement happens in this
//    process.
//
// ## Biometry, considered and rejected
//
// `.userPresence` or `.biometryCurrentSet` on the enclave key would mean every
// key agreement prompts for Face ID. The engine does key agreements in the
// background, while the phone is locked, to keep insulin delivery running.
// Requiring presence would turn a locked phone into a stopped pump. The access
// control therefore carries no biometric flag, and this comment is why.
//
// ## What is deliberately not claimed
//
// - Not "the key is in the Secure Enclave". It is not; it cannot be.
// - Not "the key cannot be extracted by an attacker with code execution in
//   this app". It can, while the device is unlocked, from process memory.
// - `.dataProtectionKeychain` is not a lesser bug — it is the correct answer
//   on a device or process with no enclave, and it is still
//   `ThisDeviceOnly` and still off every backup.

/// What is known to protect a host-held private key at rest.
///
/// This is an *attestation*, not a request. It reports what the platform
/// actually gave, and no case overstates it.
public enum HostKeyProtection: Sendable, Hashable, CustomStringConvertible {
    /// Data-protection keychain, `AfterFirstUnlockThisDeviceOnly`, not
    /// synchronisable — **and** the stored bytes are sealed under a
    /// non-extractable Secure Enclave P-256 key that exists only on this
    /// device. The X25519 private key itself is not in the enclave; nothing's
    /// X25519 private key can be.
    case secureEnclaveSealed

    /// Data-protection keychain, `AfterFirstUnlockThisDeviceOnly`, not
    /// synchronisable. No enclave was available, so the keychain's own
    /// device-bound encryption is the whole of the protection.
    case dataProtectionKeychain

    /// The macOS file keychain, which does not honour `kSecAttrAccessible`.
    /// Only reachable from an unsigned test process.
    case fileKeychain

    /// Process memory, lost at exit. Tests only.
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
///
/// The enclave key's own `dataRepresentation` is an opaque, device-bound blob
/// — it is not the key, it is a handle the enclave will honour only on this
/// device — and is itself kept in the same keychain item class.
struct SecureEnclaveSealer: Sendable {
    private let key: SecureEnclave.P256.KeyAgreement.PrivateKey
    /// Marks a sealed value, so a store that gained an enclave after writing
    /// plain items can still tell the two apart.
    static let marker: UInt8 = 0x01
    private static let ephemeralPublicBytes = 65 // X9.63 uncompressed P-256

    /// Loads the enclave key for `items`, creating it the first time.
    ///
    /// Returns nil whenever the platform will not give one — a simulator, an
    /// unsigned process, a device without an enclave. That is a fallback, not
    /// a failure: the caller then reports `.dataProtectionKeychain` and means
    /// it.
    static func resolve(items: KeychainItems, account: String) -> SecureEnclaveSealer? {
        guard SecureEnclave.isAvailable else { return nil }

        if let handle = (try? items.read(account)) ?? nil {
            if let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: handle) {
                return SecureEnclaveSealer(key: key)
            }
            // A handle this enclave will not honour is not something to work
            // around: replacing it would silently orphan every key sealed
            // under it. Fall back and say so.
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
    ///
    /// A fresh ephemeral key per seal, so two keys sealed under the same
    /// enclave key share no AES key and no nonce space.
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

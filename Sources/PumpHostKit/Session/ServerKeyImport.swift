import Clibsodium
import Foundation
import Sodium

#if canImport(CryptoKit)
import CryptoKit
#endif

// Importing a **server key** out of a `pendora://session` link.
//
// ## Why this lives here and not in the driver
//
// A `pendora://` link is an app-to-app transport. It is produced by
// `nightscout/ypso-pandora` on the user's phone and handed to this app by the
// operating system. Nothing in it is pump protocol: no byte of it ever goes
// on the air. The driver's business is what the pump sees, and the only thing
// the driver ever learns from this file is that a key named by a `KeyRef`
// now exists in the host's keystore. It never learns the link, the password,
// the bundle, or the key.
//
// (Rockit draws the same line: its own Pendora parser is in the phone app
// layer, not in the driver.)
//
// ## Why nothing here is hand-written
//
// Opening the bundle needs Argon2id and XChaCha20-Poly1305. Both come from
// libsodium, the reference implementation of both, through `swift-sodium`
// pinned at an exact release. There is no hash, KDF or cipher written out in
// this package, and there must never be one.
//
// ## The one error
//
// Every way a link or a bundle can fail — a wrong password, a tampered
// ciphertext, a KDF parameter out of bounds, a wrong version, a duplicated
// parameter, an oversize payload, bad base64, bad hex, bytes that are not
// JSON — produces exactly one refusal, `.couldNotBeRead`, with one fixed
// sentence. A parser that reports *which* check failed is an oracle: it tells
// whoever fed it the link how far their guess got. The only refusals with
// their own words are "no pump key in here" and "more than one pump in here";
// both are said only after the tag verified, and neither quotes a byte of the
// bundle. The pump's serial comes from inside the bundle (`vault.sessions` is
// keyed by it), so it too is reported only after the tag verified.

/// Why a server-key import was refused.
///
/// No case carries any part of the link, the password, the bundle or the key,
/// and no case is parameterised by anything read out of them.
public enum ServerKeyImportError: Error, Hashable, Sendable, CustomStringConvertible {
    /// Not a `pendora://session` link at all. Said before anything is
    /// decoded, and it is the one refusal that does not burn the link: the
    /// user simply opened the wrong thing.
    case notAPendoraLink

    /// The link, or the bundle inside it, could not be read. *Everything*
    /// lands here on purpose — see the note above.
    case couldNotBeRead

    /// The bundle opened and carries no usable server key for any pump.
    case noKeyForThisPump

    /// The bundle opened and names more than one pump, so which pump the key
    /// is for is not decidable here.
    case severalPumpsInThisTransfer

    /// The key was read and this device's keystore would not take it, or
    /// would not give the same key back. Nothing was kept.
    case couldNotStore

    /// A one-shot link was offered twice.
    case alreadyUsed

    public var description: String {
        switch self {
        case .notAPendoraLink:
            return "this link is not a pump key transfer"
        case .couldNotBeRead:
            return "this transfer could not be read; ask for a new link"
        case .noKeyForThisPump:
            return "this transfer carries no pump key"
        case .severalPumpsInThisTransfer:
            return "this transfer covers more than one pump; export just one"
        case .couldNotStore:
            return "this device's keystore would not hold the key"
        case .alreadyUsed:
            return "this transfer link has already been used; ask for a new one"
        }
    }
}

// MARK: - The link

/// A parsed `pendora://session?d=<base64url(bundle)>&k=<base64url(password)>`.
///
/// Holds two secrets and is the only thing in this package that does. Both
/// are `[UInt8]` rather than `Data` so that `wipe()` can actually overwrite
/// them; a `Data` handed around as a value is copy-on-write and zeroing a
/// copy allocates a new buffer and wipes *that*.
///
/// Nothing here logs, echoes, stores or re-serialises either half, and the
/// type has no `description`: a `print` of one must not be able to spill it.
public struct PendoraSessionLink: Sendable {
    public static let scheme = "pendora"
    public static let host = "session"

    /// The whole link, before anything is decoded. 256 KiB is already three
    /// orders of magnitude more than a real one.
    static let maxLinkBytes = 256 * 1024
    /// The bundle, decoded.
    static let maxBundleBytes = 192 * 1024
    /// The password, decoded.
    static let maxPasswordBytes = 1024

    /// The bundle JSON, as UTF-8 bytes.
    var bundle: [UInt8]
    /// The password, as the UTF-8 bytes Argon2id is fed.
    ///
    /// Pendora's `k` is 16 random bytes written as lowercase hex and then
    /// base64url-encoded, and the password Argon2id takes is that hex
    /// *string*, as text. Its UTF-8 bytes are exactly the bytes `k` decodes
    /// to, so no `String` is ever made here — which is the point: a `String`
    /// could not be wiped afterwards.
    var password: [UInt8]

    /// Whether this is one of ours, decoding nothing.
    ///
    /// Recognition only: a link that gets past this is burned even if it then
    /// fails to parse.
    public static func looksLikeOne(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host?.lowercased() == host
    }

    /// - Throws: `ServerKeyImportError.couldNotBeRead` for every malformation
    ///   there is, and `.notAPendoraLink` only when the scheme or host is
    ///   someone else's.
    public init(_ url: URL) throws {
        guard Self.looksLikeOne(url) else { throw ServerKeyImportError.notAPendoraLink }

        let text = url.absoluteString
        // Bounds first, on the link as it arrived, before a decoder sees a
        // byte of it.
        guard text.utf8.count <= Self.maxLinkBytes else { throw ServerKeyImportError.couldNotBeRead }

        guard
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let items = components.queryItems
        else { throw ServerKeyImportError.couldNotBeRead }

        // `queryItems` percent-decodes, which is how a `=` that arrived as
        // `%3D` becomes padding again. It also keeps duplicates, which is how
        // a repeated `d` or `k` is caught: last-wins would let anyone append
        // their own payload to someone else's link.
        var encodedBundle: String?
        var encodedPassword: String?
        for item in items {
            switch item.name {
            case "d":
                guard encodedBundle == nil else { throw ServerKeyImportError.couldNotBeRead }
                encodedBundle = item.value
            case "k":
                guard encodedPassword == nil else { throw ServerKeyImportError.couldNotBeRead }
                encodedPassword = item.value
            default:
                // A parameter this format does not define is ignored, not
                // refused: the producer is free to add one, and refusing
                // would make this app the reason a newer Pendora cannot
                // share.
                continue
            }
        }

        guard
            let encodedBundle, let encodedPassword,
            // Bound the *encoded* lengths too, so an oversize payload is
            // refused before it is expanded into memory.
            encodedBundle.utf8.count <= Self.encodedCeiling(for: Self.maxBundleBytes),
            encodedPassword.utf8.count <= Self.encodedCeiling(for: Self.maxPasswordBytes),
            var bundle = Self.base64URLDecode(encodedBundle),
            var password = Self.base64URLDecode(encodedPassword),
            bundle.count <= Self.maxBundleBytes, !bundle.isEmpty,
            password.count <= Self.maxPasswordBytes, !password.isEmpty
        else {
            throw ServerKeyImportError.couldNotBeRead
        }

        // Moved, not copied: zeroing the locals here would only make
        // copy-on-write allocate a second buffer and wipe that one. `wipe()`
        // is what overwrites these, and the intake calls it on every path.
        self.bundle = bundle
        self.password = password
    }

    /// Overwrite both halves. Idempotent.
    public mutating func wipe() {
        zero(&bundle)
        zero(&password)
    }

    /// The most base64 characters `count` bytes can be written in, padding
    /// included.
    static func encodedCeiling(for count: Int) -> Int { ((count + 2) / 3) * 4 + 4 }

    /// base64url, padded or unpadded. Rejects anything outside the alphabet —
    /// `Data(base64Encoded:)` without `.ignoreUnknownCharacters` does that for
    /// us, so a link with a stray character is refused rather than silently
    /// decoded to something shorter.
    static func base64URLDecode(_ text: String) -> [UInt8]? {
        var standard = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard !standard.contains("=") || standard.hasSuffix("=") else { return nil }
        while standard.count % 4 != 0 { standard += "=" }
        guard let data = Data(base64Encoded: standard) else { return nil }
        return [UInt8](data)
    }
}

// MARK: - The sealed bundle

/// Opening one sealed, password-derived bundle.
///
/// A protocol because the bundle format belongs to another app and may grow a
/// second shape; it is not a seam for a second *implementation of crypto*.
/// The only conformer that ships is libsodium-backed.
public protocol SealedBundleOpener: Sendable {
    /// The plaintext inside `bundle`, or `ServerKeyImportError.couldNotBeRead`.
    ///
    /// Conformers must not report *why*: see the note at the top of this file.
    func open(bundle: [UInt8], password: [UInt8]) throws -> [UInt8]
}

/// The Pendora bundle, opened with libsodium.
///
/// ```json
/// { "version": 1,
///   "kdf": { "name": "argon2id", "t": 2, "m": 19456, "p": 1 },
///   "saltHex": "…", "nonceHex": "…(24 bytes)", "ciphertextHex": "…‖tag" }
/// ```
///
/// Hex throughout, not base64 — the outer link is base64url and the inner
/// bundle is hex, and mixing the two up is the first thing to get wrong.
/// No AAD: the producer seals with none, and adding one here would simply
/// never open a real bundle.
public struct LibsodiumBundleOpener: SealedBundleOpener {
    /// Constructing `Sodium` is what runs `sodium_init()`, and it is
    /// idempotent: the initialisation is a `static let` inside the library,
    /// so this is a handful of struct inits and not a second init of
    /// libsodium. Computed rather than stored because `Sodium` does not
    /// declare `Sendable`, and this type must.
    private var sodium: Sodium { Sodium() }

    public init() {}

    // Bounds, all applied before any work is done. Every one of them is a
    // refusal with the same words as a wrong password.
    static let supportedVersion = 1
    static let kdfName = "argon2id"
    static let minTime = 1
    static let maxTime = 10
    /// 256 MiB, in KiB. A bundle that asks for more is asking this phone to
    /// die rather than to decrypt.
    static let maxMemoryKiB = 256 * 1024
    static let minSaltBytes = 16
    static let maxSaltBytes = 64
    static let nonceBytes = 24
    /// 16 bytes of tag plus at least one byte of ciphertext.
    static let minCiphertextBytes = 17
    static let maxCiphertextBytes = 65536
    static let derivedKeyBytes = 32

    public func open(bundle: [UInt8], password: [UInt8]) throws -> [UInt8] {
        // The bundle is JSON that came off a link, so it is parsed as hostile
        // input. The copy is a `Data` we own and can overwrite afterwards.
        var raw = Data(bundle)
        defer { raw.resetBytes(in: 0 ..< raw.count) }

        guard
            let parsed = try? JSONSerialization.jsonObject(with: raw, options: []),
            let object = parsed as? [String: Any]
        else { throw ServerKeyImportError.couldNotBeRead }

        // `version` must be the number 1. A JSON string "1" is a bad version,
        // not a bad number, and both are refused identically.
        guard
            Self.integer(object["version"]) == Self.supportedVersion,
            let kdf = object["kdf"] as? [String: Any],
            let name = kdf["name"] as? String,
            name == Self.kdfName,
            let time = Self.integer(kdf["t"]),
            let memoryKiB = Self.integer(kdf["m"]),
            let parallelism = Self.integer(kdf["p"])
        else { throw ServerKeyImportError.couldNotBeRead }

        // libsodium's `crypto_pwhash` fixes Argon2 parallelism at 1; there is
        // no argument for it. Pendora's own default is `p: 1`, so every real
        // bundle passes. A bundle that declares anything else is refused
        // **here, explicitly** rather than being handed to a KDF that would
        // quietly compute the p=1 answer and hand back a key that is not the
        // one the producer derived — or, worse, open a bundle under weaker
        // parameters than the ones it declares.
        guard parallelism == 1 else { throw ServerKeyImportError.couldNotBeRead }

        guard
            time >= Self.minTime, time <= Self.maxTime,
            // libsodium's own floor is 8 KiB; the `8 * p` arm is Argon2's
            // rule and is what this would need if parallelism ever became
            // settable.
            memoryKiB >= max(8, 8 * parallelism), memoryKiB <= Self.maxMemoryKiB,
            let saltHex = object["saltHex"] as? String,
            let nonceHex = object["nonceHex"] as? String,
            let ciphertextHex = object["ciphertextHex"] as? String,
            var salt = Self.hexDecode(saltHex),
            let nonce = Self.hexDecode(nonceHex),
            let ciphertext = Self.hexDecode(ciphertextHex),
            salt.count >= Self.minSaltBytes, salt.count <= Self.maxSaltBytes,
            nonce.count == Self.nonceBytes,
            ciphertext.count >= Self.minCiphertextBytes,
            ciphertext.count <= Self.maxCiphertextBytes
        else { throw ServerKeyImportError.couldNotBeRead }

        defer { zero(&salt) }

        guard
            var key = derive(
                password: password,
                salt: salt,
                time: time,
                memoryKiB: memoryKiB
            )
        else { throw ServerKeyImportError.couldNotBeRead }
        defer { zero(&key) }

        // XChaCha20-Poly1305, 24-byte nonce, 16-byte tag at the end of the
        // ciphertext, no additional data. A wrong password and a tampered
        // ciphertext are the same `nil` here, which is exactly what the one
        // error above is for.
        guard let plaintext = sodium.aead.xchacha20poly1305ietf.decrypt(
            authenticatedCipherText: ciphertext,
            secretKey: key,
            nonce: nonce,
            additionalData: nil
        ) else { throw ServerKeyImportError.couldNotBeRead }

        return plaintext
    }

    /// Argon2id, through libsodium's `crypto_pwhash` with
    /// `crypto_pwhash_ALG_ARGON2ID13`.
    ///
    /// Called straight on `Clibsodium` rather than through `Sodium.pwHash`
    /// for two reasons. The wrapper maps the password through `Int8.init`,
    /// which *traps* on any byte over 0x7F — and the password here comes off
    /// a link, so a hostile one would crash the app rather than be refused.
    /// It also refuses any salt that is not exactly `crypto_pwhash_SALTBYTES`
    /// before it calls anything, which would hide that refusal behind a
    /// `nil` we could not tell from a bad key.
    ///
    /// `crypto_pwhash` reads exactly `crypto_pwhash_SALTBYTES` (16) of salt
    /// and takes no salt length. The format admits 16–64, so a salt that is
    /// not 16 is refused here rather than silently truncated to its first 16
    /// bytes — which would derive a key under a salt nobody declared. Every
    /// bundle Pendora writes uses 16.
    private func derive(
        password: [UInt8],
        salt: [UInt8],
        time: Int,
        memoryKiB: Int
    ) -> [UInt8]? {
        guard salt.count == Int(crypto_pwhash_saltbytes()) else { return nil }
        // KiB in the bundle, bytes in libsodium. Checked for overflow rather
        // than trusted: `m` came off a link.
        let (memoryBytes, overflowed) = memoryKiB.multipliedReportingOverflow(by: 1024)
        guard !overflowed else { return nil }

        var output = [UInt8](repeating: 0, count: Self.derivedKeyBytes)
        let status = password.withUnsafeBufferPointer { passwordBuffer in
            salt.withUnsafeBufferPointer { saltBuffer in
                output.withUnsafeMutableBufferPointer { outputBuffer in
                    crypto_pwhash(
                        outputBuffer.baseAddress!,
                        UInt64(Self.derivedKeyBytes),
                        UnsafeRawPointer(passwordBuffer.baseAddress!)
                            .assumingMemoryBound(to: CChar.self),
                        UInt64(passwordBuffer.count),
                        saltBuffer.baseAddress!,
                        UInt64(time),
                        size_t(memoryBytes),
                        crypto_pwhash_alg_argon2id13()
                    )
                }
            }
        }
        guard status == 0 else {
            zero(&output)
            return nil
        }
        return output
    }

    /// A JSON number that is a whole, non-negative `Int`. A float, a string,
    /// a bool or something past `Int` is not one.
    ///
    /// `true` has to be excluded by its CoreFoundation type: a JSON boolean
    /// comes back as an `NSNumber` that answers `as? NSNumber` *and*
    /// `is Bool`, and so does the number 1 — the two are indistinguishable
    /// by Swift casting alone.
    static func integer(_ value: Any?) -> Int? {
        guard
            let number = value as? NSNumber,
            CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID()
        else { return nil }
        // `NSNumber` will happily narrow 2.5 to 2; compare both ways so it
        // cannot.
        let integer = number.intValue
        guard Double(integer) == number.doubleValue, integer >= 0 else { return nil }
        return integer
    }

    /// Strict hex: an even number of hex digits and nothing else. Not a
    /// primitive — a base conversion.
    static func hexDecode(_ text: String) -> [UInt8]? {
        let characters = Array(text.utf8)
        guard characters.count % 2 == 0 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(characters.count / 2)
        var index = 0
        while index < characters.count {
            guard
                let high = nibble(characters[index]),
                let low = nibble(characters[index + 1])
            else {
                zero(&out)
                return nil
            }
            out.append(high << 4 | low)
            index += 2
        }
        return out
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30 ... 0x39: return byte - 0x30 // 0-9
        case 0x61 ... 0x66: return byte - 0x61 + 10 // a-f
        case 0x41 ... 0x46: return byte - 0x41 + 10 // A-F
        default: return nil
        }
    }
}

// MARK: - What the user is shown

#if canImport(CryptoKit)

/// A server key that was imported, as a user interface may show it.
///
/// Deliberately not the key, and there is no way back to it from any of these
/// fields. The fingerprint is a *public* value: it is the leading four bytes
/// of the X25519 public half, which is what Pendora can show beside the same
/// key so the user can see the two match.
public struct ImportedServerKey: Sendable, Hashable {
    /// The pump this key was asked for, as the bundle spells a serial.
    public let serial: String
    /// Which of the pump's eight server-key slots this key belongs in.
    public let slot: Int
    /// Eight lowercase hex characters of the public half.
    public let fingerprint: String
    /// What actually holds the private half on this device. Reported by the
    /// keystore, not requested — see `HostKeyProtection`.
    public let protection: HostKeyProtection
    /// What the user has to be told, because the key arrived as a link.
    public let exposure: SessionExposure
    /// The pump's six-byte BLE address, when the bundle names one. Pairing
    /// needs it and the bundle has it, so nothing has to be scanned for.
    public let address: Data?

    public init(
        serial: String,
        slot: Int,
        fingerprint: String,
        protection: HostKeyProtection,
        address: Data? = nil,
        exposure: SessionExposure = .travelledThroughTheSystem
    ) {
        self.serial = serial
        self.slot = slot
        self.fingerprint = fingerprint
        self.protection = protection
        self.address = address
        self.exposure = exposure
    }

    /// The `KeyRef` the host files this key under, and the name the driver
    /// will ask for it by.
    public var keyRef: String { ServerKeyImport.keyRef(forSerial: serial) }
}

// MARK: - The import

/// Takes a server key out of an opened Pendora bundle and files it under a
/// `KeyRef`.
///
/// The sessions in the bundle — the session key, the pump's public key, the
/// counters, the phone's own identity — are read past and dropped. This job
/// is the server key and nothing else: a session imported from here would be
/// a second, unvalidated route into `Slot.session`, and `SessionImport` is
/// the only thing allowed to decide that.
///
/// ## What cannot be wiped
///
/// `JSONSerialization` hands back `String`s. Swift `String`s are immutable
/// and there is no supported way to overwrite one's storage, so the hex text
/// of the private key exists in this process's heap until the allocator
/// reuses it. Everything this file *owns* — the link, the password, the
/// derived key, the plaintext, the decoded key bytes — is overwritten. The
/// strings are not, and nothing here pretends otherwise. Replacing
/// `JSONSerialization` with a wipeable parser would mean writing a JSON
/// parser for a secret format, which is its own, larger risk.
public struct ServerKeyImport: Sendable {
    /// `Action.keyAgree` names a host key with a plain string; this is the
    /// one the server key goes under.
    public static func keyRef(forSerial serial: String) -> String { "server.\(serial)" }

    /// The pump has eight server-key slots.
    static let slotCount = 8
    static let privateKeyBytes = 32

    private let crypto: CryptoKitCryptoProvider
    private let opener: any SealedBundleOpener

    public init(crypto: CryptoKitCryptoProvider, opener: any SealedBundleOpener = LibsodiumBundleOpener()) {
        self.crypto = crypto
        self.opener = opener
    }

    /// Everything `import` checks, and nothing written.
    public func inspect(from link: PendoraSessionLink) throws -> ImportedServerKey {
        try withServerKey(in: link) { privateKey, slot, serial, address in
            try describe(privateKey: privateKey, slot: slot, forSerial: serial, address: address)
        }
    }

    /// Files the key under the serial the bundle itself names.
    ///
    /// Fails closed: nothing is written unless every check passed, and
    /// anything written before a later check failed is erased again.
    public func `import`(from link: PendoraSessionLink) throws -> ImportedServerKey {
        try withServerKey(in: link) { privateKey, slot, serial, address in
            try file(privateKey: privateKey, slot: slot, forSerial: serial, address: address)
        }
    }

    /// One decryption per call; no plaintext is held between calls.
    private func withServerKey<T>(
        in link: PendoraSessionLink,
        _ body: (_ privateKey: [UInt8], _ slot: Int, _ serial: String, _ address: Data?) throws -> T
    ) throws -> T {
        var plaintext = try opener.open(bundle: link.bundle, password: link.password)
        defer { zero(&plaintext) }
        return try Self.withServerKey(inPlaintext: plaintext, body)
    }

    /// What `import` would report, with nothing stored.
    private func describe(privateKey: [UInt8], slot: Int, forSerial serial: String, address: Data?) throws -> ImportedServerKey {
        var keyData = Data(privateKey)
        defer { keyData.resetBytes(in: 0 ..< keyData.count) }

        guard
            let publicKey = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keyData)
            .publicKey.rawRepresentation,
            publicKey.count == 32
        else { throw ServerKeyImportError.couldNotBeRead }

        return ImportedServerKey(
            serial: serial,
            slot: slot,
            fingerprint: publicKey.prefix(4).map { String(format: "%02x", $0) }.joined(),
            protection: crypto.keyProtection,
            address: address
        )
    }

    /// The store-and-confirm half, with the key in exactly one buffer.
    private func file(privateKey: [UInt8], slot: Int, forSerial serial: String, address: Data?) throws -> ImportedServerKey {
        let ref = Self.keyRef(forSerial: serial)
        var keyData = Data(privateKey)
        defer { keyData.resetBytes(in: 0 ..< keyData.count) }

        do {
            // Refuses a key that is not a usable X25519 scalar, and refuses
            // an all-zero one — the single value that makes every agreement
            // produce the all-zero secret.
            try crypto.importAgreementKey(keyData, for: ref)
        } catch {
            try? crypto.eraseKey(ref)
            throw ServerKeyImportError.couldNotStore
        }

        // Read the public half back out of the keystore. This is the only
        // read-back there is — `CryptoKeyStore` has no accessor for a private
        // half — and it is what says the write landed and came back
        // unchanged.
        let storedPublic: Data
        do {
            storedPublic = try crypto.publicKey(for: ref)
        } catch {
            try? crypto.eraseKey(ref)
            throw ServerKeyImportError.couldNotStore
        }

        let expectedPublic = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keyData)
            .publicKey.rawRepresentation
        guard let expectedPublic, expectedPublic == storedPublic, storedPublic.count == 32 else {
            try? crypto.eraseKey(ref)
            throw ServerKeyImportError.couldNotStore
        }

        return ImportedServerKey(
            serial: serial,
            slot: slot,
            fingerprint: storedPublic.prefix(4).map { String(format: "%02x", $0) }.joined(),
            protection: crypto.keyProtection,
            address: address
        )
    }

    /// The server key and the serial it is filed under, handed to `body` and
    /// overwritten the moment `body` returns.
    ///
    /// A closure rather than a return value so the key lives in exactly one
    /// buffer: returning an array would leave the callee's copy and the
    /// caller's copy sharing storage, and zeroing either of them would only
    /// make copy-on-write allocate a third and wipe that.
    static func withServerKey<T>(
        inPlaintext plaintext: [UInt8],
        _ body: (_ privateKey: [UInt8], _ slot: Int, _ serial: String, _ address: Data?) throws -> T
    ) throws -> T {
        var raw = Data(plaintext)
        defer { raw.resetBytes(in: 0 ..< raw.count) }

        guard
            let parsed = try? JSONSerialization.jsonObject(with: raw, options: []),
            let root = parsed as? [String: Any]
        else { throw ServerKeyImportError.couldNotBeRead }

        // The export wraps the vault in a backup envelope. Accept a bare
        // vault too: this is not the place to be clever about which of the
        // producer's two shapes arrived.
        let vault = (root["vault"] as? [String: Any]) ?? root
        // Two shapes in the wild: a record keyed by serial, and `SecureExport`'s
        // array of sessions, where the serial is inside each one.
        var sessions: [String: Any] = (vault["sessions"] as? [String: Any]) ?? [:]
        if sessions.isEmpty, let list = vault["sessions"] as? [[String: Any]] {
            for session in list {
                guard let serial = (session["pump"] as? [String: Any])?["serial"] as? String
                    ?? session["pump_serial"] as? String
                else { continue }
                sessions[serial] = session
            }
        }
        let vaultKey = vault["serverKey"] as? [String: Any]

        // Sorted: a bundle must resolve the same way every time.
        let serials = sessions.keys.sorted()
        let withOwnKey = serials.filter {
            (sessions[$0] as? [String: Any])?["serverKey"] is [String: Any]
        }

        let serial: String
        let entry: [String: Any]
        switch (withOwnKey.count, serials.count) {
        case (1, _):
            serial = withOwnKey[0]
            entry = (sessions[serial] as! [String: Any])["serverKey"] as! [String: Any]
        case (0, 1):
            // One pump named, only the vault-wide key: it can be for no other.
            guard let vaultKey else { throw ServerKeyImportError.noKeyForThisPump }
            serial = serials[0]
            entry = vaultKey
        case (0, 0):
            throw ServerKeyImportError.noKeyForThisPump
        case (0, _):
            guard vaultKey != nil else { throw ServerKeyImportError.noKeyForThisPump }
            throw ServerKeyImportError.severalPumpsInThisTransfer
        default:
            throw ServerKeyImportError.severalPumpsInThisTransfer
        }

        // The serial comes out of a bundle and becomes a `KeyRef`.
        guard Self.isAcceptableSerial(serial) else { throw ServerKeyImportError.couldNotBeRead }

        guard
            let hex = entry["privateKeyHex"] as? String,
            let slot = LibsodiumBundleOpener.integer(entry["slot"]),
            slot < slotCount,
            var privateKey = LibsodiumBundleOpener.hexDecode(hex),
            privateKey.count == privateKeyBytes,
            privateKey.contains(where: { $0 != 0 })
        else { throw ServerKeyImportError.couldNotBeRead }

        defer { zero(&privateKey) }
        return try body(privateKey, slot, serial, Self.address(in: sessions[serial] as? [String: Any]))
    }

    /// The pump's BLE address as the bundle spells it: six bytes, colon-hex
    /// or bare hex. Absent or malformed reads as absent — pairing refuses
    /// without one rather than guessing.
    static func address(in session: [String: Any]?) -> Data? {
        guard let session else { return nil }
        // Pandora nests it: `session.pump.mac` (`PumpIdentity`). The flat
        // spellings are the key-export format's.
        let pump = session["pump"] as? [String: Any]
        guard let text = (pump?["mac"] ?? session["pump_mac"] ?? session["pumpMac"] ?? session["mac"]) as? String
        else { return nil }
        let hex = text.replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        guard hex.count == 12, let bytes = LibsodiumBundleOpener.hexDecode(hex), bytes.count == 6
        else { return nil }
        return Data(bytes)
    }

    static let maxSerialCharacters = 32

    static func isAcceptableSerial(_ serial: String) -> Bool {
        guard !serial.isEmpty, serial.count <= maxSerialCharacters else { return false }
        return serial.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "-")
        }
    }
}

// MARK: - Intake

/// Reading a `pendora://session` link the operating system handed us.
///
/// Shares one `OneShotLinks` with `SessionLinkIntake`, so a link is burned
/// once across both kinds: the same URL cannot be spent as a session and then
/// again as a server key.
public actor PendoraLinkIntake {
    private let importer: ServerKeyImport
    private let once: OneShotLinks

    /// - Parameter once: pass the same one the session intake has.
    public init(importer: ServerKeyImport, once: OneShotLinks = OneShotLinks()) {
        self.importer = importer
        self.once = once
    }

    /// Files nothing and burns nothing, so the following `import` still works.
    public func inspect(link url: URL) async throws -> ImportedServerKey {
        guard PendoraSessionLink.looksLikeOne(url) else {
            throw ServerKeyImportError.notAPendoraLink
        }
        guard await !once.hasConsumed(url) else { throw ServerKeyImportError.alreadyUsed }

        var link = try PendoraSessionLink(url)
        defer { link.wipe() }
        return try importer.inspect(from: link)
    }

    /// Burn the link, then open it and file the key.
    ///
    /// The burn comes **before** the decryption, not after it. A link that
    /// failed to open is still a link that has been seen, and retrying it can
    /// only ever be a second guess at the same password. A link of a foreign
    /// scheme is not burned at all: nothing of ours was in it, and the user
    /// may simply have opened the wrong thing.
    @discardableResult
    public func `import`(link url: URL) async throws -> ImportedServerKey {
        guard PendoraSessionLink.looksLikeOne(url) else {
            throw ServerKeyImportError.notAPendoraLink
        }
        guard await !once.hasConsumed(url) else { throw ServerKeyImportError.alreadyUsed }
        await once.burn(url)

        var link = try PendoraSessionLink(url)
        defer { link.wipe() }
        return try importer.import(from: link)
    }

    public func hasConsumed(_ url: URL) async -> Bool {
        await once.hasConsumed(url)
    }
}

#endif

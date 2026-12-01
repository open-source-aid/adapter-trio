import Clibsodium
import Foundation
import Sodium

#if canImport(CryptoKit)
import CryptoKit
#endif

// Importing a **server key** out of a `pendora://session` link.

/// Why a server-key import was refused.
public enum ServerKeyImportError: Error, Hashable, Sendable, CustomStringConvertible {
    /// Not a `pendora://session` link at all.
    case notAPendoraLink

    /// The link, or the bundle inside it, could not be read.
    case couldNotBeRead

    /// The bundle opened and carries no usable server key for any pump.
    case noKeyForThisPump

    /// The bundle opened and names more than one pump, so which pump the key
    /// is for is not decidable here.
    case severalPumpsInThisTransfer

    /// The key was read and this device's keystore would not take it, or
    /// would not give the same key back.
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

/// A parsed
/// `pendora://session?d=<base64url(bundle)>&k=<base64url(password)>`.
public struct PendoraSessionLink: Sendable {
    public static let scheme = "pendora"
    public static let host = "session"

    /// The whole link, before anything is decoded.
    static let maxLinkBytes = 256 * 1024
    /// The bundle, decoded.
    static let maxBundleBytes = 192 * 1024
    /// The password, decoded.
    static let maxPasswordBytes = 1024

    /// The bundle JSON, as UTF-8 bytes.
    var bundle: [UInt8]
    /// The password, as the UTF-8 bytes Argon2id is fed.
    var password: [UInt8]

    /// Whether this is one of ours, decoding nothing.
    public static func looksLikeOne(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host?.lowercased() == host
    }

    /// - Throws: `ServerKeyImportError.couldNotBeRead` for every malformation
    /// there is, and `.notAPendoraLink` only when the scheme or host is
    /// someone else's.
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
        // copy-on-write allocate a second buffer and wipe that one.
        self.bundle = bundle
        self.password = password
    }

    /// Overwrite both halves.
    public mutating func wipe() {
        zero(&bundle)
        zero(&password)
    }

    /// The most base64 characters `count` bytes can be written in, padding
    /// included.
    static func encodedCeiling(for count: Int) -> Int { ((count + 2) / 3) * 4 + 4 }

    /// base64url, padded or unpadded.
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
public protocol SealedBundleOpener: Sendable {
    /// The plaintext inside `bundle`, or
    /// `ServerKeyImportError.couldNotBeRead`.
    func open(bundle: [UInt8], password: [UInt8]) throws -> [UInt8]
}

/// The Pendora bundle, opened with libsodium.
public struct LibsodiumBundleOpener: SealedBundleOpener {
    /// Constructing `Sodium` is what runs `sodium_init()`, and it is
    /// idempotent: the initialisation is a `static let` inside the library,
    /// so this is a handful of struct inits and not a second init of
    /// libsodium.
    private var sodium: Sodium { Sodium() }

    public init() {}

    // Bounds, all applied before any work is done.
    static let supportedVersion = 1
    static let kdfName = "argon2id"
    static let minTime = 1
    static let maxTime = 10
    /// 256 MiB, in KiB.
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
        // input.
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
        // no argument for it.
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
        // ciphertext, no additional data.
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
    private func derive(
        password: [UInt8],
        salt: [UInt8],
        time: Int,
        memoryKiB: Int
    ) -> [UInt8]? {
        guard salt.count == Int(crypto_pwhash_saltbytes()) else { return nil }
        // KiB in the bundle, bytes in libsodium.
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

    /// A JSON number that is a whole, non-negative `Int`.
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

    /// Strict hex: an even number of hex digits and nothing else.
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
public struct ImportedServerKey: Sendable, Hashable {
    /// The pump this key was asked for, as the bundle spells a serial.
    public let serial: String
    /// Which of the pump's eight server-key slots this key belongs in.
    public let slot: Int
    /// Eight lowercase hex characters of the public half.
    public let fingerprint: String
    /// What actually holds the private half on this device.
    public let protection: HostKeyProtection
    /// What the user has to be told, because the key arrived as a link.
    public let exposure: SessionExposure
    /// The pump's six-byte BLE address, when the bundle names one.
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

        // Read the public half back out of the keystore.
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

        // The export wraps the vault in a backup envelope.
        let vault = (root["vault"] as? [String: Any]) ?? root
        // Two shapes in the wild: a record keyed by serial, and
        // `SecureExport`'s array of sessions, where the serial is inside each
        // one.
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
            // One pump named, only the vault-wide key: it can be for no
            // other.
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
    /// or bare hex.
    static func address(in session: [String: Any]?) -> Data? {
        guard let session else { return nil }
        // Pandora nests it: `session.pump.mac` (`PumpIdentity`).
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
public actor PendoraLinkIntake {
    private let importer: ServerKeyImport
    private let once: OneShotLinks

    /// - Parameter once: pass the same one the session intake has.
    public init(importer: ServerKeyImport, once: OneShotLinks = OneShotLinks()) {
        self.importer = importer
        self.once = once
    }

    /// Files nothing and burns nothing, so the following `import` still
    /// works.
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

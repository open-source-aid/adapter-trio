import Foundation
import Sodium
import XCTest
@testable import PumpHostKit

#if canImport(CryptoKit)
import CryptoKit

// A `pendora://session` link is reachable from outside the app and carries a
// pump's server key. Everything here is hostile input until it is not.
//
// No real link, bundle, key or password appears in this file: every bundle is
// sealed here, with the same library that opens it, under cheap KDF
// parameters (`t: 1`, the 8 KiB floor, `p: 1`) so the suite stays fast.

// MARK: - Building a bundle

/// Seals a payload exactly the way `ypso-pandora`'s `sealBundle` does, so the
/// opener is tested against the producer's shape rather than against itself.
enum TestBundle {
    static var sodium: Sodium { Sodium() }

    /// A 32-byte X25519 private key with no zero bytes, so "non-zero" is not
    /// what makes a test pass.
    static let serverPrivateKey: [UInt8] = (1 ... 32).map { UInt8($0) }
    static let serial = "10155555"
    static let otherSerial = "10166666"
    static let slot = 3

    /// The password shape Pendora produces: 16 random bytes as lowercase hex,
    /// used as *text*. Fixed here so the test is deterministic.
    static let password = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"

    /// The plaintext an export carries: a backup envelope around a vault.
    static func payload(
        serial: String = serial,
        slot: Int = slot,
        privateKey: [UInt8] = serverPrivateKey,
        includeVaultKey: Bool = true,
        sessionCarriesKey: Bool = true
    ) -> [String: Any] {
        var vault: [String: Any] = [
            "version": 1,
            "phone": ["privateKeyHex": String(repeating: "ab", count: 32), "createdAt": 1_700_000_000],
            "sessions": [
                serial: session(serial: serial, slot: slot, privateKey: privateKey, carriesKey: sessionCarriesKey)
            ]
        ]
        if includeVaultKey {
            vault["serverKey"] = [
                "slot": slot,
                "privateKeyHex": hex(privateKey),
                "installedAt": 1_700_000_000
            ]
        }
        return [
            "backupVersion": 1,
            "exportedAt": 1_700_000_000,
            "vault": vault,
            "counters": [:] as [String: Any]
        ]
    }

    /// A vault naming two pumps.
    static func twoPumpPayload(
        sessionsCarryKeys: Bool = true,
        otherCarriesKey: Bool = true
    ) -> [String: Any] {
        var vault: [String: Any] = [
            "version": 1,
            "sessions": [
                serial: session(serial: serial, carriesKey: sessionsCarryKeys),
                otherSerial: session(
                    serial: otherSerial,
                    slot: 5,
                    privateKey: [UInt8](repeating: 0x42, count: 32),
                    carriesKey: sessionsCarryKeys && otherCarriesKey
                )
            ]
        ]
        if !sessionsCarryKeys {
            vault["serverKey"] = [
                "slot": slot,
                "privateKeyHex": hex(serverPrivateKey),
                "installedAt": 1_700_000_000
            ]
        }
        return ["backupVersion": 1, "vault": vault]
    }

    static func session(
        serial: String,
        slot: Int = slot,
        privateKey: [UInt8] = serverPrivateKey,
        carriesKey: Bool = true
    ) -> [String: Any] {
        var session: [String: Any] = [
            "pump": ["serial": serial],
            // Read past, every one of them: this import is the server key
            // and nothing else.
            "sharedKeyHex": String(repeating: "cd", count: 32),
            "pumpPublicKeyHex": String(repeating: "ef", count: 32),
            "createdAt": 1_700_000_000,
            "expiresAt": 1_800_000_000,
            "counters": ["readCounter": 0, "writeCounter": 0, "rebootCounter": 0]
        ]
        if carriesKey {
            session["serverKey"] = [
                "slot": slot,
                "privateKeyHex": hex(privateKey),
                "installedAt": 1_700_000_000
            ]
        }
        return session
    }

    /// `{version, kdf, saltHex, nonceHex, ciphertextHex}` — hex, not base64.
    static func sealed(
        payload: [String: Any] = payload(),
        password: String = password,
        version: Any = 1,
        kdfName: String = "argon2id",
        time: Int = 1,
        memoryKiB: Int = 8,
        /// What the bundle *declares*. The sealing always uses 1, because
        /// that is all libsodium can do — a bundle that declares more is a
        /// bundle that must be refused, not one that must open.
        declaredParallelism: Int = 1,
        mutate: ([String: Any]) -> [String: Any] = { $0 }
    ) -> [String: Any] {
        let salt = [UInt8](sodium.randomBytes.buf(length: 16)!)
        let key = sodium.pwHash.hash(
            outputLength: 32,
            passwd: Array(password.utf8),
            salt: salt,
            opsLimit: time,
            memLimit: memoryKiB * 1024,
            alg: .Argon2ID13
        )!
        let plain = Array(try! JSONSerialization.data(withJSONObject: payload, options: []))
        let sealed: (authenticatedCipherText: [UInt8], nonce: [UInt8]) =
            sodium.aead.xchacha20poly1305ietf.encrypt(
                message: plain,
                secretKey: key,
                additionalData: nil
            )!
        return mutate([
            "version": version,
            "kdf": ["name": kdfName, "t": time, "m": memoryKiB, "p": declaredParallelism],
            "saltHex": hex(salt),
            "nonceHex": hex(sealed.nonce),
            "ciphertextHex": hex(sealed.authenticatedCipherText)
        ])
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func base64url(_ bytes: [UInt8], padded: Bool = false) -> String {
        var text = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        if !padded { text = text.replacingOccurrences(of: "=", with: "") }
        return text
    }

    /// A whole link, from a bundle object and a password.
    static func link(
        bundle: [String: Any] = sealed(),
        password: String = password,
        padded: Bool = false,
        percentEncodePadding: Bool = false,
        extra: String = ""
    ) -> URL {
        let json = Array(try! JSONSerialization.data(withJSONObject: bundle, options: []))
        var d = base64url(json, padded: padded)
        var k = base64url(Array(password.utf8), padded: padded)
        if percentEncodePadding {
            d = d.replacingOccurrences(of: "=", with: "%3D")
            k = k.replacingOccurrences(of: "=", with: "%3D")
        }
        return URL(string: "pendora://session?d=\(d)&k=\(k)\(extra)")!
    }
}

// MARK: - The tests

final class ServerKeyImportTests: XCTestCase {
    private func makeImport() -> (ServerKeyImport, CryptoKitCryptoProvider) {
        let crypto = CryptoKitCryptoProvider(keys: InMemoryCryptoKeyStore())
        return (ServerKeyImport(crypto: crypto), crypto)
    }

    private var ref: String { ServerKeyImport.keyRef(forSerial: TestBundle.serial) }

    private var expectedPublicKey: Data {
        try! Curve25519.KeyAgreement.PrivateKey(
            rawRepresentation: Data(TestBundle.serverPrivateKey)
        ).publicKey.rawRepresentation
    }

    // MARK: A link that works

    func testAValidLinkFilesTheServerKeyUnderItsKeyRefAndSaysWhichSlot() throws {
        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link())

        let imported = try importer.import(from: link)

        XCTAssertEqual(imported.slot, TestBundle.slot)
        XCTAssertEqual(imported.serial, TestBundle.serial)
        XCTAssertEqual(imported.keyRef, "server.\(TestBundle.serial)")
        XCTAssertTrue(crypto.hasKey(for: ref))

        // The key itself never leaves the keystore, so what proves the right
        // 32 bytes landed is the public half it answers with.
        XCTAssertEqual(try crypto.publicKey(for: ref), expectedPublicKey)

        // Eight hex characters of that public half, for the user to compare
        // against what Pendora shows.
        XCTAssertEqual(imported.fingerprint.count, 8)
        XCTAssertEqual(
            imported.fingerprint,
            expectedPublicKey.prefix(4).map { String(format: "%02x", $0) }.joined()
        )
        XCTAssertFalse(imported.fingerprint.contains(where: { !$0.isHexDigit }))

        // It reports what actually holds the key, and it says the link has
        // already been through the system.
        XCTAssertEqual(imported.protection, .memoryOnly)
        XCTAssertEqual(imported.exposure, .travelledThroughTheSystem)
        XCTAssertTrue(imported.exposure.description.contains("pair the pump again"))
    }

    func testThePaddingMayBeThereOrPercentEncodedOrAbsent() throws {
        for (name, url) in [
            ("unpadded", TestBundle.link(padded: false)),
            ("padded", TestBundle.link(padded: true)),
            ("percent-encoded padding", TestBundle.link(padded: true, percentEncodePadding: true))
        ] {
            let (importer, crypto) = makeImport()
            let link = try PendoraSessionLink(url)
            let imported = try importer.import(from: link)
            XCTAssertEqual(imported.slot, TestBundle.slot, name)
            XCTAssertEqual(try crypto.publicKey(for: ref), expectedPublicKey, name)
        }
    }

    func testAParameterThisFormatDoesNotDefineIsIgnoredRatherThanRefused() throws {
        let (importer, _) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(extra: "&v=2"))
        XCTAssertEqual(try importer.import(from: link).slot, TestBundle.slot)
    }

    func testTheSessionKeyIsPreferredOverTheVaultWideKey() throws {
        // The per-session key is slot 3; the vault-wide one here is slot 5
        // with a different key. Taking the session one is what must happen.
        var payload = TestBundle.payload()
        var vault = payload["vault"] as! [String: Any]
        vault["serverKey"] = [
            "slot": 5,
            "privateKeyHex": TestBundle.hex([UInt8](repeating: 0x42, count: 32)),
            "installedAt": 1
        ]
        payload["vault"] = vault

        let (importer, _) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(bundle: TestBundle.sealed(payload: payload)))
        XCTAssertEqual(try importer.import(from: link).slot, TestBundle.slot)
    }

    func testTheVaultWideKeyIsTheFallbackWhenTheSessionCarriesNone() throws {
        let payload = TestBundle.payload(sessionCarriesKey: false)

        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(bundle: TestBundle.sealed(payload: payload)))
        let imported = try importer.import(from: link)
        XCTAssertEqual(imported.slot, TestBundle.slot)
        XCTAssertEqual(imported.serial, TestBundle.serial)
        XCTAssertEqual(try crypto.publicKey(for: ref), expectedPublicKey)
    }

    // MARK: The serial comes out of the bundle

    func testImportFilesTheKeyUnderTheSerialTheBundleNames() throws {
        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link())

        let imported = try importer.import(from: link)

        XCTAssertEqual(imported.serial, TestBundle.serial)
        XCTAssertEqual(imported.keyRef, "server.\(TestBundle.serial)")
        XCTAssertTrue(crypto.hasKey(for: ref))
        XCTAssertFalse(crypto.hasKey(for: ServerKeyImport.keyRef(forSerial: TestBundle.otherSerial)))
    }

    func testInspectReportsThePumpAndStoresNothing() throws {
        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link())

        let seen = try importer.inspect(from: link)

        XCTAssertEqual(seen.serial, TestBundle.serial)
        XCTAssertEqual(seen.slot, TestBundle.slot)
        XCTAssertEqual(
            seen.fingerprint,
            expectedPublicKey.prefix(4).map { String(format: "%02x", $0) }.joined()
        )
        XCTAssertEqual(seen.protection, .memoryOnly)
        XCTAssertFalse(crypto.hasKey(for: ref))

        // And what it reported is what the import then files.
        XCTAssertEqual(try importer.import(from: link), seen)
        XCTAssertEqual(try crypto.publicKey(for: ref), expectedPublicKey)
    }

    func testInspectRefusesAMalformedBundleWithoutStoringAnything() throws {
        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(password: "0f1e2d3c4b5a69788796a5b4c3d2e1f1"))
        XCTAssertThrowsError(try importer.inspect(from: link)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .couldNotBeRead)
        }
        XCTAssertFalse(crypto.hasKey(for: ref))
    }

    func testASerialTheBundleCannotNameSafelyIsRefused() throws {
        for serial in ["", "../../etc", String(repeating: "9", count: 33), "1015 5555"] {
            let (importer, crypto) = makeImport()
            let link = try PendoraSessionLink(
                TestBundle.link(bundle: TestBundle.sealed(payload: TestBundle.payload(serial: serial)))
            )
            XCTAssertThrowsError(try importer.import(from: link), serial) { error in
                XCTAssertEqual(error as? ServerKeyImportError, .couldNotBeRead, serial)
            }
            XCTAssertFalse(crypto.hasKey(for: ServerKeyImport.keyRef(forSerial: serial)), serial)
        }
    }

    // MARK: More than one pump in one bundle

    func testTwoPumpsEachWithTheirOwnKeyAreRefusedAsAChoiceThisCannotMake() throws {
        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(
            TestBundle.link(bundle: TestBundle.sealed(payload: TestBundle.twoPumpPayload()))
        )
        XCTAssertThrowsError(try importer.inspect(from: link)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .severalPumpsInThisTransfer)
        }
        XCTAssertThrowsError(try importer.import(from: link)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .severalPumpsInThisTransfer)
        }
        XCTAssertFalse(crypto.hasKey(for: ref))
        XCTAssertFalse(crypto.hasKey(for: ServerKeyImport.keyRef(forSerial: TestBundle.otherSerial)))
    }

    func testTwoPumpsSharingOneVaultWideKeyAreRefusedRatherThanGuessedAt() throws {
        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(
            bundle: TestBundle.sealed(payload: TestBundle.twoPumpPayload(sessionsCarryKeys: false))
        ))
        XCTAssertThrowsError(try importer.import(from: link)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .severalPumpsInThisTransfer)
        }
        XCTAssertFalse(crypto.hasKey(for: ref))
        XCTAssertFalse(crypto.hasKey(for: ServerKeyImport.keyRef(forSerial: TestBundle.otherSerial)))
    }

    func testASecondPumpWithoutAKeyOfItsOwnDoesNotMakeTheChoiceAmbiguous() throws {
        let payload = TestBundle.twoPumpPayload(otherCarriesKey: false)

        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(bundle: TestBundle.sealed(payload: payload)))
        let imported = try importer.import(from: link)

        XCTAssertEqual(imported.serial, TestBundle.serial)
        XCTAssertEqual(try crypto.publicKey(for: ref), expectedPublicKey)
        XCTAssertFalse(crypto.hasKey(for: ServerKeyImport.keyRef(forSerial: TestBundle.otherSerial)))
    }

    func testABundleWithNoServerKeyAnywhereIsRefused() throws {
        let payload = TestBundle.payload(includeVaultKey: false, sessionCarriesKey: false)

        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(bundle: TestBundle.sealed(payload: payload)))
        XCTAssertThrowsError(try importer.inspect(from: link)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .noKeyForThisPump)
        }
        XCTAssertThrowsError(try importer.import(from: link)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .noKeyForThisPump)
        }
        XCTAssertFalse(crypto.hasKey(for: ref))
    }

    // MARK: The one error

    /// Every malformation of the link or the bundle, each refused with the
    /// *same* message. A parser that says which check failed is an oracle.
    private func malformedLinks() -> [(String, URL)] {
        let goodJSON = Array(try! JSONSerialization.data(withJSONObject: TestBundle.sealed(), options: []))
        let d = TestBundle.base64url(goodJSON)
        let k = TestBundle.base64url(Array(TestBundle.password.utf8))

        var tamperedBundle = TestBundle.sealed()
        var ciphertext = TestBundle.hexBytes(tamperedBundle["ciphertextHex"] as! String)
        ciphertext[0] ^= 0x01
        tamperedBundle["ciphertextHex"] = TestBundle.hex(ciphertext)

        return [
            ("wrong password", TestBundle.link(password: "0f1e2d3c4b5a69788796a5b4c3d2e1f1")),
            ("tampered ciphertext", TestBundle.link(bundle: tamperedBundle)),

            // Version
            ("version 2", TestBundle.link(bundle: TestBundle.sealed(version: 2))),
            ("version as a string", TestBundle.link(bundle: TestBundle.sealed(version: "1"))),

            // KDF parameters, every bound
            ("unknown kdf", TestBundle.link(bundle: TestBundle.sealed(kdfName: "scrypt"))),
            ("t = 0", TestBundle.link(bundle: TestBundle.sealed(time: 1) { mutated($0, "kdf", "t", 0) })),
            ("t = 11", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "kdf", "t", 11) })),
            ("m below the floor", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "kdf", "m", 7) })),
            ("m past 256 MiB", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "kdf", "m", 256 * 1024 + 1) })),
            ("t is a float", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "kdf", "t", 1.5) })),
            ("kdf missing", TestBundle.link(bundle: TestBundle.sealed { var b = $0; b["kdf"] = nil; return b })),

            // Field shapes
            ("salt too short", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "saltHex", TestBundle.hex([UInt8](repeating: 1, count: 8))) })),
            ("salt too long", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "saltHex", TestBundle.hex([UInt8](repeating: 1, count: 65))) })),
            ("nonce not 24 bytes", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "nonceHex", TestBundle.hex([UInt8](repeating: 1, count: 23))) })),
            ("ciphertext shorter than a tag", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "ciphertextHex", TestBundle.hex([UInt8](repeating: 1, count: 16))) })),
            ("ciphertext past the ceiling", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "ciphertextHex", TestBundle.hex([UInt8](repeating: 1, count: 65537))) })),

            // Hex
            ("odd-length hex", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "saltHex", "abc") })),
            ("non-hex digits", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "saltHex", String(repeating: "zz", count: 16)) })),
            ("base64 where hex belongs", TestBundle.link(bundle: TestBundle.sealed { mutated($0, "nonceHex", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA") })),

            // The bundle is not a bundle
            ("not JSON", URL(string: "pendora://session?d=\(TestBundle.base64url(Array("not json at all".utf8)))&k=\(k)")!),
            ("JSON that is not an object", URL(string: "pendora://session?d=\(TestBundle.base64url(Array("[1,2,3]".utf8)))&k=\(k)")!),

            // The link itself
            ("no d", URL(string: "pendora://session?k=\(k)")!),
            ("no k", URL(string: "pendora://session?d=\(d)")!),
            ("no parameters at all", URL(string: "pendora://session")!),
            ("duplicated d", URL(string: "pendora://session?d=\(d)&d=\(d)&k=\(k)")!),
            ("duplicated k", URL(string: "pendora://session?d=\(d)&k=\(k)&k=\(k)")!),
            ("d is not base64url", URL(string: "pendora://session?d=****&k=\(k)")!),
            ("d is standard base64", URL(string: "pendora://session?d=\(Data(goodJSON).base64EncodedString().replacingOccurrences(of: "=", with: ""))%2B&k=\(k)")!),
            ("d empty", URL(string: "pendora://session?d=&k=\(k)")!),
            ("k empty", URL(string: "pendora://session?d=\(d)&k=")!),
            ("whole link past 256 KiB", URL(string: "pendora://session?d=\(d)&k=\(k)&pad=\(String(repeating: "A", count: 256 * 1024))")!),
            ("d past 192 KiB decoded", URL(string: "pendora://session?d=\(String(repeating: "A", count: 300 * 1024))&k=\(k)")!),
            ("k past 1 KiB decoded", URL(string: "pendora://session?d=\(d)&k=\(String(repeating: "A", count: 4096))")!)
        ]
    }

    func testEveryMalformationGivesTheSameOneRefusal() throws {
        let expected = ServerKeyImportError.couldNotBeRead
        for (name, url) in malformedLinks() {
            let (importer, crypto) = makeImport()
            do {
                let link = try PendoraSessionLink(url)
                _ = try importer.import(from: link)
                XCTFail("expected a refusal: \(name)")
            } catch let error as ServerKeyImportError {
                XCTAssertEqual(error, expected, name)
                XCTAssertEqual(error.description, expected.description, name)
            } catch {
                XCTFail("unexpected error for \(name): \(error)")
            }
            // Fail closed: nothing stored, for any of them.
            XCTAssertFalse(crypto.hasKey(for: ref), name)
        }
    }

    // MARK: Parallelism

    func testABundleDeclaringMoreThanOneLaneIsRefusedRatherThanOpenedWithOne() throws {
        // libsodium fixes Argon2 parallelism at 1. This bundle is sealed with
        // 1 — so a reader that ignored `p` would open it happily — and
        // declares 2. It must be refused, with the same words as everything
        // else.
        for declared in [0, 2, 4] {
            let (importer, crypto) = makeImport()
            let url = TestBundle.link(bundle: TestBundle.sealed(declaredParallelism: declared))
            let link = try PendoraSessionLink(url)
            XCTAssertThrowsError(try importer.import(from: link)) { error in
                XCTAssertEqual(error as? ServerKeyImportError, .couldNotBeRead, "p = \(declared)")
            }
            XCTAssertFalse(crypto.hasKey(for: ref))
        }
    }

    // MARK: The key inside

    func testAKeyThatIsNotAUsableServerKeyIsRefusedLikeAnythingElse() throws {
        let cases: [(String, [String: Any])] = [
            ("31 bytes", ["slot": 1, "privateKeyHex": TestBundle.hex([UInt8](repeating: 7, count: 31))]),
            ("33 bytes", ["slot": 1, "privateKeyHex": TestBundle.hex([UInt8](repeating: 7, count: 33))]),
            ("all zero", ["slot": 1, "privateKeyHex": String(repeating: "00", count: 32)]),
            ("slot 8", ["slot": 8, "privateKeyHex": TestBundle.hex(TestBundle.serverPrivateKey)]),
            ("slot -1", ["slot": -1, "privateKeyHex": TestBundle.hex(TestBundle.serverPrivateKey)]),
            ("no slot", ["privateKeyHex": TestBundle.hex(TestBundle.serverPrivateKey)]),
            ("no key", ["slot": 1]),
            ("key is not hex", ["slot": 1, "privateKeyHex": String(repeating: "zz", count: 32)])
        ]
        for (name, entry) in cases {
            var payload = TestBundle.payload(includeVaultKey: false)
            var vault = payload["vault"] as! [String: Any]
            var sessions = vault["sessions"] as! [String: Any]
            var session = sessions[TestBundle.serial] as! [String: Any]
            session["serverKey"] = entry
            sessions[TestBundle.serial] = session
            vault["sessions"] = sessions
            payload["vault"] = vault

            let (importer, crypto) = makeImport()
            let link = try PendoraSessionLink(TestBundle.link(bundle: TestBundle.sealed(payload: payload)))
            XCTAssertThrowsError(try importer.import(from: link), name) { error in
                XCTAssertEqual(error as? ServerKeyImportError, .couldNotBeRead, name)
            }
            XCTAssertFalse(crypto.hasKey(for: ref), name)
        }
    }

    // MARK: The one refusal with its own words

    func testABundleWithNoKeyForThisPumpSaysSoAndQuotesNothing() throws {
        var payload = TestBundle.payload(includeVaultKey: false)
        // Keep a session, for a different pump.
        var vault = payload["vault"] as! [String: Any]
        vault["sessions"] = [:] as [String: Any]
        payload["vault"] = vault

        let (importer, crypto) = makeImport()
        let link = try PendoraSessionLink(TestBundle.link(bundle: TestBundle.sealed(payload: payload)))

        XCTAssertThrowsError(try importer.import(from: link)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .noKeyForThisPump)
            XCTAssertNotEqual(
                ServerKeyImportError.noKeyForThisPump.description,
                ServerKeyImportError.couldNotBeRead.description
            )
        }
        XCTAssertFalse(crypto.hasKey(for: ServerKeyImport.keyRef(forSerial: TestBundle.otherSerial)))
    }

    // MARK: Nothing leaks into a message

    func testNoRefusalEverQuotesTheLinkThePasswordOrTheBundle() throws {
        let bundle = TestBundle.sealed()
        let url = TestBundle.link(bundle: bundle, password: "0000000000000000000000000000dead")

        var descriptions: [String] = []
        for error in [
            ServerKeyImportError.notAPendoraLink,
            .couldNotBeRead,
            .noKeyForThisPump,
            .severalPumpsInThisTransfer,
            .couldNotStore,
            .alreadyUsed
        ] {
            descriptions.append(error.description)
            descriptions.append("\(error)")
        }

        let secrets = [
            TestBundle.hex(TestBundle.serverPrivateKey),
            TestBundle.password,
            "0000000000000000000000000000dead",
            bundle["ciphertextHex"] as! String,
            bundle["saltHex"] as! String,
            bundle["nonceHex"] as! String,
            url.absoluteString,
            url.query!
        ]

        for description in descriptions {
            for secret in secrets {
                XCTAssertFalse(description.contains(secret))
                // And no long run of the secret either, not just the whole of
                // it: eight characters of a key is already a fingerprint.
                XCTAssertFalse(description.contains(String(secret.prefix(8))))
            }
            // A refusal is a sentence, not a dump.
            XCTAssertLessThan(description.count, 120)
        }
    }

    // MARK: One shot

    func testALinkIsBurnedOnRecognitionSoAFailedOpenStillConsumesIt() async throws {
        let (importer, crypto) = makeImport()
        let intake = PendoraLinkIntake(importer: importer)
        // A link that is ours, and that will not open.
        let url = TestBundle.link(password: "0f1e2d3c4b5a69788796a5b4c3d2e1f1")

        await XCTAssertThrowsErrorAsync(try await intake.import(link: url)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .couldNotBeRead)
        }
        XCTAssertFalse(crypto.hasKey(for: ref))

        let consumed = await intake.hasConsumed(url)
        XCTAssertTrue(consumed)
        await XCTAssertThrowsErrorAsync(try await intake.import(link: url)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .alreadyUsed)
        }
    }

    func testASuccessfulLinkIsAlsoBurned() async throws {
        let (importer, crypto) = makeImport()
        let intake = PendoraLinkIntake(importer: importer)
        let url = TestBundle.link()

        let imported = try await intake.import(link: url)
        XCTAssertEqual(imported.slot, TestBundle.slot)
        XCTAssertEqual(try crypto.publicKey(for: ref), expectedPublicKey)

        await XCTAssertThrowsErrorAsync(try await intake.import(link: url)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .alreadyUsed)
        }
    }

    func testALinkOfAForeignSchemeIsNotBurned() async throws {
        let (importer, _) = makeImport()
        let intake = PendoraLinkIntake(importer: importer)
        for text in ["trio://pump-session?d=AAAA", "https://session?d=AAAA", "pendora://pair?d=AAAA"] {
            let url = URL(string: text)!
            await XCTAssertThrowsErrorAsync(try await intake.import(link: url)) { error in
                XCTAssertEqual(error as? ServerKeyImportError, .notAPendoraLink, text)
            }
            let consumed = await intake.hasConsumed(url)
            XCTAssertFalse(consumed, text)
        }
    }

    func testOneLinkIsBurnedOnceAcrossBothKindsOfIntake() async throws {
        // A `OneShotLinks` shared with the session intake is what makes a
        // link that carried two kinds of secret burn once.
        let once = OneShotLinks()
        let (importer, _) = makeImport()
        let intake = PendoraLinkIntake(importer: importer, once: once)
        let url = TestBundle.link()

        await once.burn(url)
        await XCTAssertThrowsErrorAsync(try await intake.import(link: url)) { error in
            XCTAssertEqual(error as? ServerKeyImportError, .alreadyUsed)
        }
    }

    // MARK: Recognition

    func testRecognitionIsSchemeAndHostAndNothingElse() {
        XCTAssertTrue(PendoraSessionLink.looksLikeOne(URL(string: "pendora://session?d=A&k=B")!))
        XCTAssertTrue(PendoraSessionLink.looksLikeOne(URL(string: "PENDORA://SESSION?d=A")!))
        XCTAssertFalse(PendoraSessionLink.looksLikeOne(URL(string: "pendora://pair?d=A")!))
        XCTAssertFalse(PendoraSessionLink.looksLikeOne(URL(string: "trio://session?d=A")!))
        XCTAssertFalse(PendoraSessionLink.looksLikeOne(URL(string: "file:///tmp/x")!))
    }

    func testWipingALinkOverwritesBothHalves() throws {
        var link = try PendoraSessionLink(TestBundle.link())
        XCTAssertFalse(link.bundle.isEmpty)
        XCTAssertFalse(link.password.isEmpty)
        link.wipe()
        XCTAssertTrue(link.bundle.allSatisfy { $0 == 0 })
        XCTAssertTrue(link.password.allSatisfy { $0 == 0 })
    }
}

// MARK: - Small helpers

extension TestBundle {
    static func hexBytes(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            out.append(UInt8(text[index ..< next], radix: 16)!)
            index = next
        }
        return out
    }
}

/// Replace a top-level field of a sealed bundle.
private func mutated(_ bundle: [String: Any], _ key: String, _ value: Any) -> [String: Any] {
    var copy = bundle
    copy[key] = value
    return copy
}

/// Replace a field inside the bundle's `kdf` object.
private func mutated(_ bundle: [String: Any], _ outer: String, _ inner: String, _ value: Any) -> [String: Any] {
    var copy = bundle
    var nested = copy[outer] as! [String: Any]
    nested[inner] = value
    copy[outer] = nested
    return copy
}

#endif

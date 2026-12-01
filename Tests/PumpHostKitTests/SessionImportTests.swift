import XCTest
@testable import PumpHostKit
@testable import YpsoKit

/// A session blob, built here.
///
/// This is the one place in the package that knows the record layout, it is a
/// test, and it stays one: building a session is not the host's job. It is
/// `tests/e2e_support/mod.rs` in `pump-ypso`, byte for byte, so what these
/// tests import is what that driver's own suite drives a pump with.
///
/// Nothing in it is a real secret: a key of `0x42`s and a password of `0x5A`s,
/// the same published test values the driver's simulator uses.
enum TestBlob {
    static let serial: UInt32 = 10_155_555
    static let address = Data([0xEC, 0x2A, 0xF0, 0x01, 0x02, 0x03])

    static func crc32(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (crc & 1 == 1 ? 0xFFFF_FFFF : 0))
            }
        }
        return ~crc
    }

    /// A valid blob, with `edit` applied to the body before the checksum is
    /// taken — so an edit produces a *valid* variation, not a corrupt one.
    static func make(_ edit: (inout Data) -> Void = { _ in }) -> Data {
        var body = Data("YB".utf8)
        body.append(contentsOf: [1, 0]) // version, flags
        body.append(address)
        body.append(littleEndian: serial)
        body.append(Data(repeating: 0x42, count: 32)) // session key
        body.append(littleEndian: Int64(-1)) // write counter
        body.append(littleEndian: Int64(-1)) // read counter
        body.append(littleEndian: UInt32(0)) // counter epoch
        body.append(littleEndian: Int64(0)) // validity
        body.append(0) // validity kind
        body.append(Data(repeating: 7, count: 16)) // nonce prefix
        body.append(1) // one credential
        body.append(2) // code length
        body.append(contentsOf: Array("O2".utf8))
        body.append(Data(repeating: 0x5A, count: 16)) // authorisation password
        edit(&body)
        var blob = body
        blob.append(littleEndian: crc32(body))
        return blob
    }

    /// A blob whose checksum no longer covers its body.
    static func corrupted() -> Data {
        var blob = make()
        blob[20] ^= 0x01
        return blob
    }
}

private extension Data {
    mutating func append(littleEndian value: UInt32) {
        append(contentsOf: Swift.withUnsafeBytes(of: value.littleEndian, Array.init))
    }

    mutating func append(littleEndian value: Int64) {
        append(contentsOf: Swift.withUnsafeBytes(of: value.littleEndian, Array.init))
    }
}

/// Importing a pairing produced elsewhere.
///
/// This is the one suite that drives a *real* engine past `Unpaired`, which
/// the host can do because the two things the driver loads a session through
/// — the store and the keystore — are the host's own. There is no Rust change
/// behind it and nothing fakes a paired engine.
final class SessionImportTests: XCTestCase {
    private func makeImporter(
        store: InMemoryStore = InMemoryStore(),
        engine: (@Sendable () throws -> any PumpEngine)? = nil
    ) throws -> (SessionImport, InMemoryStore, HostServices) {
        let (services, _, store, _) = HostServices.inProcess(device: AlwaysAnswering(), store: store)
        let config = Config(address: TestBlob.address, utcOffsetSecs: 0)
        let importer: SessionImport
        if let engine {
            let info = try YpsoDriver.require().info()
            importer = SessionImport(
                driverInfo: info,
                services: services,
                validator: YpsoSessionValidator(),
                resendable: YpsoDriver.resendableCharacteristics(in: info),
                makeEngine: engine
            )
        } else {
            importer = try YpsoDriver.sessionImport(services: services, config: config)
        }
        return (importer, store, services)
    }

    // MARK: - The happy path

    func testAValidSessionImportsAndTheRealEngineComesUpPaired() async throws {
        let (importer, store, services) = try makeImporter()
        let blob = TestBlob.make()

        let imported = try await importer.import(
            blob,
            expecting: PumpIdentity(serial: TestBlob.serial, address: TestBlob.address)
        )

        XCTAssertEqual(imported.serial, TestBlob.serial)
        XCTAssertEqual(imported.address, TestBlob.address)
        XCTAssertEqual(imported.addressText, "EC:2A:F0:01:02:03")
        XCTAssertEqual(imported.version, 1)
        XCTAssertFalse(imported.keyless)
        XCTAssertEqual(imported.credentialCodes, [UInt8(ascii: "O")])

        // It is in the slot the driver declared, wrapped, and it is what the
        // engine loads: a second, independent engine reaches `paired` too.
        let stored = try XCTUnwrap(store.contents(of: .session))
        XCTAssertNotEqual(stored, blob, "the session must be wrapped, not stored in clear")
        let engine = try YpsoDriver.require().newEngine(
            variantId: "ypso",
            config: Config(address: TestBlob.address, utcOffsetSecs: 0)
        )
        let host = PumpHost(driverInfo: try YpsoDriver.require().info(), engine: engine, services: services)
        try await host.run()
        let state = await host.engineState
        XCTAssertEqual(state, .paired)
        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty, "\(violations)")
    }

    func testTheImportedSessionCarriesNeitherKeyNorPassword() async throws {
        let (importer, _, _) = try makeImporter()
        let imported = try await importer.import(TestBlob.make())
        let rendered = String(describing: imported)
        XCTAssertFalse(rendered.contains("66, 66"), rendered) // 0x42, the key
        XCTAssertFalse(rendered.contains("90, 90"), rendered) // 0x5A, the password
        XCTAssertEqual(imported.exposure, nil, "an in-app import has nothing to warn about")
    }

    // MARK: - Fail closed

    /// Every refusal, and the same assertion after each one: the store is
    /// untouched. Validation happens before the write, so a blob that does
    /// not pass never reaches the keychain.
    func testEveryInvalidSessionIsRefusedAndNothingIsWritten() async throws {
        var truncated = TestBlob.make()
        truncated = truncated.prefix(50)
        // Edited before the checksum is taken, so this is a well-formed
        // record that simply is not a session.
        let wrongMagic = TestBlob.make { $0[0] = UInt8(ascii: "X") }

        let cases: [(String, Data, SessionImportError)] = [
            ("empty", Data(), .notASession),
            ("not a session at all", Data("hello there".utf8), .notASession),
            ("wrong magic", wrongMagic, .notASession),
            ("truncated", truncated, .truncated),
            ("corrupt checksum", TestBlob.corrupted(), .corrupt),
            ("unsupported version", TestBlob.make { $0[2] = 2 }, .unsupportedVersion(2)),
            ("keyless without the opn feature", TestBlob.make { $0[2] = 4; $0[3] = 1 }, .unsupportedVersion(4)),
            ("malformed credentials", TestBlob.make { $0[91] = 2 }, .malformed),
            ("all-zero nonce prefix", TestBlob.make { $0.replaceSubrange(75 ..< 91, with: Data(repeating: 0, count: 16)) }, .malformed)
        ]

        for (name, blob, expected) in cases {
            let (importer, store, _) = try makeImporter()
            await XCTAssertThrowsErrorAsync(try await importer.import(blob), name) { error in
                XCTAssertEqual(error as? SessionImportError, expected, name)
            }
            XCTAssertNil(store.contents(of: .session), "\(name) must not reach the store")
        }
    }

    func testMalformedCredentialsAreRefusedAsMalformedNotAccepted() throws {
        // The credential list is where a hostile blob has the most room, so
        // it gets its own set: a non-printable code, too many credentials,
        // and trailing bytes after the last one.
        let (importer, _, _) = try makeImporter()
        for blob in [
            TestBlob.make { $0[93] = 0x20 },
            TestBlob.make { $0[91] = 9 },
            TestBlob.make { $0.append(0) }
        ] {
            XCTAssertThrowsError(try importer.inspect(blob)) { error in
                XCTAssertEqual(error as? SessionImportError, .malformed)
            }
        }
    }

    func testAPairingForAnotherPumpIsRefusedWhenAPumpWasNamed() async throws {
        let (importer, store, _) = try makeImporter()
        let blob = TestBlob.make()

        await XCTAssertThrowsErrorAsync(
            try await importer.import(blob, expecting: PumpIdentity(serial: 10_155_556))
        ) { error in
            XCTAssertEqual(
                error as? SessionImportError,
                .wrongPump(expected: "10155556", found: "10155555")
            )
        }
        await XCTAssertThrowsErrorAsync(
            try await importer.import(blob, expecting: PumpIdentity(address: Data([1, 2, 3, 4, 5, 6])))
        ) { error in
            XCTAssertEqual(
                error as? SessionImportError,
                .wrongPump(expected: "01:02:03:04:05:06", found: "EC:2A:F0:01:02:03")
            )
        }
        XCTAssertNil(store.contents(of: .session))

        // And an import with nothing named is not a check that passed: it is
        // a check that was not asked for, so it still succeeds.
        XCTAssertNoThrow(try importer.inspect(blob))
    }

    func testAStoreThatRefusesTheWriteIsReportedWithoutQuotingTheSession() async throws {
        let (importer, store, _) = try makeImporter(store: InMemoryStore(mode: .failing))
        await XCTAssertThrowsErrorAsync(try await importer.import(TestBlob.make())) { error in
            XCTAssertEqual(error as? SessionImportError, .couldNotStore)
        }
        XCTAssertNil(store.contents(of: .session))
    }

    func testASessionThatDoesNotBringAnEngineUpIsErasedAgain() async throws {
        // The confirmation is not a formality: whatever is written has to
        // produce a paired engine, and anything else is rolled back rather
        // than left in the keychain for the next launch to find.
        let (importer, store, _) = try makeImporter(engine: { ScriptedEngine(state: .unpaired) })
        await XCTAssertThrowsErrorAsync(try await importer.import(TestBlob.make())) { error in
            XCTAssertEqual(error as? SessionImportError, .engineDidNotPair(.unpaired))
        }
        XCTAssertNil(store.contents(of: .session), "a session that did not pair must not survive")
    }

    // MARK: - E10, as far as Swift allows

    func testNoRefusalEverQuotesTheSession() async throws {
        let blob = TestBlob.make()
        let (importer, _, _) = try makeImporter()

        var rendered: [String] = []
        for candidate in [TestBlob.corrupted(), TestBlob.make { $0[2] = 2 }, TestBlob.make { $0[91] = 2 }, blob] {
            do {
                _ = try importer.inspect(candidate, expecting: PumpIdentity(serial: 1))
                XCTFail("expected a refusal")
            } catch {
                rendered.append("\(error) \(String(describing: error))")
            }
        }
        // Plus the write and confirmation failures, which are the two that
        // see the bytes rather than just the summary.
        let (failing, _, _) = try makeImporter(store: InMemoryStore(mode: .failing))
        do { _ = try await failing.import(blob) } catch { rendered.append("\(error) \(String(describing: error))") }
        let (unpaired, _, _) = try makeImporter(engine: { ScriptedEngine(state: .unpaired) })
        do { _ = try await unpaired.import(blob) } catch { rendered.append("\(error) \(String(describing: error))") }

        let haystack = rendered.joined(separator: "\n").lowercased()
        XCTAssertFalse(haystack.isEmpty)
        // No four consecutive bytes of the blob, in hex or as decimal bytes.
        let bytes = Array(blob)
        for index in 0 ..< (bytes.count - 4) {
            let window = bytes[index ..< index + 4]
            let hex = window.map { String(format: "%02x", $0) }.joined()
            XCTAssertFalse(haystack.contains(hex), "a refusal quoted the session: \(hex)")
            let decimal = window.map(String.init).joined(separator: ", ")
            XCTAssertFalse(haystack.contains(decimal), "a refusal quoted the session: \(decimal)")
        }
        // And the whole thing, in the encodings it travels in.
        XCTAssertFalse(haystack.contains(blob.base64EncodedString().lowercased()))
    }
}

// MARK: - Async throws helper

func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ handler: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("expected an error: \(message)", file: file, line: line)
    } catch {
        handler(error)
    }
}

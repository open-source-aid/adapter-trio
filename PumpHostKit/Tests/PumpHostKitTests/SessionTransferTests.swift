import XCTest
@testable import PumpHostKit
@testable import YpsoKit

/// The two ways a session arrives: a link the system hands us, and a file the
/// user picked. Neither decides anything — but both are reachable from
/// outside the app, so both are read as hostile input until `SessionImport`
/// says otherwise.
final class SessionTransferTests: XCTestCase {
    /// The package ships no link parser — that is the driver's — so the
    /// intake and file paths are exercised against a stand-in conformer.
    private let format = StubLinkFormat()

    private func link(_ blob: Data) -> URL {
        URL(string: "trio://pump-session?d=\(Self.base64url(blob))")!
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func makeImporter() throws -> (SessionImport, InMemoryStore) {
        let (services, _, store, _) = HostServices.inProcess(device: AlwaysAnswering())
        let importer = try YpsoDriver.sessionImport(
            services: services,
            config: Config(address: TestBlob.address, utcOffsetSecs: 0)
        )
        return (importer, store)
    }

    // MARK: - The link





    // MARK: - One shot

    func testADeeplinkSessionIsConsumedAndTheUserIsToldToRePairIfItLeaked() async throws {
        let (importer, store) = try makeImporter()
        let intake = SessionLinkIntake(format: format, importer: importer)
        let url = link(TestBlob.make())

        let imported = try await intake.accept(url)
        XCTAssertEqual(imported.serial, TestBlob.serial)
        XCTAssertEqual(imported.origin, .deeplink)
        // The API says what the user has to be told: the link has already
        // been through the system and nothing here can take that back.
        XCTAssertEqual(imported.exposure, .travelledThroughTheSystem)
        XCTAssertTrue(imported.exposure?.description.contains("pair the pump again") ?? false)
        XCTAssertNotNil(store.contents(of: .session))

        // The same link a second time is refused, whatever it carries.
        let consumed = await intake.hasConsumed(url)
        XCTAssertTrue(consumed)
        await XCTAssertThrowsErrorAsync(try await intake.accept(url)) { error in
            XCTAssertEqual(error as? SessionImportError, .alreadyImported)
        }
    }

    func testALinkThatWasNeverReadIsNotBurned() async throws {
        // Opening the wrong thing must not cost the user their one import.
        let (importer, _) = try makeImporter()
        let intake = SessionLinkIntake(format: format, importer: importer)
        let wrong = URL(string: "trio://pump-session?v=1&d=!!!")!
        await XCTAssertThrowsErrorAsync(try await intake.accept(wrong))
        let consumed = await intake.hasConsumed(wrong)
        XCTAssertFalse(consumed)
    }

    func testALinkWhoseSessionIsRefusedIsStillBurned() async throws {
        // It failed validation, not delivery: it has been seen either way,
        // and retrying it cannot turn a corrupt session into a good one.
        let (importer, store) = try makeImporter()
        let intake = SessionLinkIntake(format: format, importer: importer)
        let url = link(TestBlob.corrupted())
        await XCTAssertThrowsErrorAsync(try await intake.accept(url)) { error in
            XCTAssertEqual(error as? SessionImportError, .corrupt)
        }
        XCTAssertNil(store.contents(of: .session))
        let consumed = await intake.hasConsumed(url)
        XCTAssertTrue(consumed)
    }

    // MARK: - The file

    func testAFileImportsAsRawBytesAsPayloadTextOrAsTheLinkItself() async throws {
        let blob = TestBlob.make()
        for contents in [
            blob,
            Data(Self.base64url(blob).utf8),
            Data("\n\(link(blob).absoluteString)\n".utf8)
        ] {
            let (importer, store) = try makeImporter()
            let intake = SessionFileIntake(format: format, importer: importer)
            let imported = try await intake.accept(contents: contents)
            XCTAssertEqual(imported.serial, TestBlob.serial)
            XCTAssertEqual(imported.origin, .file)
            // A file does not travel through the system the way a link does.
            XCTAssertNil(imported.exposure)
            XCTAssertNotNil(store.contents(of: .session))
        }
    }

    func testAnEmptyOrEnormousFileIsRefused() throws {
        XCTAssertThrowsError(try format.blob(fromFileContents: Data())) { error in
            XCTAssertEqual(error as? SessionTransferError, .missingPayload)
        }
        let huge = Data(repeating: 0x42, count: StubLinkFormat.maximumEncodedBytes + 1)
        XCTAssertThrowsError(try format.blob(fromFileContents: huge)) { error in
            guard case .tooLarge = error as? SessionTransferError else {
                return XCTFail("expected tooLarge, got \(error)")
            }
        }
    }

    func testTheFileTypeIsOneDecisionInOnePlace() {
        // The picker, the exporter and the Info.plist entry all read these,
        // so a disagreement between them is not possible.
        XCTAssertEqual(SessionFileType.fileExtension, "trio-session")
        XCTAssertEqual(SessionFileType.typeIdentifier, "org.nightscout.trio.pump-session")
    }
}

/// Stands in for the driver-side link parser, which does not live in this
/// package. It does the least a conformer can do, so the tests exercise the
/// intake and the file path rather than an encoding.
struct StubLinkFormat: SessionTransferFormat {
    static let scheme = "trio"
    static let host = "pump-session"
    static let maximumEncodedBytes = 8 * 1024

    let name = "stub"

    func blob(from url: URL) throws -> SecretBytes {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == Self.host else {
            throw SessionTransferError.notASessionLink
        }
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "d" })?.value
        else { throw SessionTransferError.missingPayload }
        guard value.count <= Self.maximumEncodedBytes else {
            throw SessionTransferError.tooLarge(bytes: value.count)
        }
        var padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while padded.count % 4 != 0 { padded.append("=") }
        guard let data = Data(base64Encoded: padded) else {
            throw SessionTransferError.malformedPayload
        }
        return SecretBytes(data)
    }

    func blob(fromFileContents contents: Data) throws -> SecretBytes {
        guard !contents.isEmpty else { throw SessionTransferError.missingPayload }
        guard contents.count <= Self.maximumEncodedBytes else {
            throw SessionTransferError.tooLarge(bytes: contents.count)
        }
        if let text = String(data: contents, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed), url.scheme != nil {
                return try blob(from: url)
            }
            var padded = trimmed.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            while padded.count % 4 != 0 { padded.append("=") }
            if let decoded = Data(base64Encoded: padded), !decoded.isEmpty {
                return SecretBytes(decoded)
            }
        }
        return SecretBytes(contents)
    }
}

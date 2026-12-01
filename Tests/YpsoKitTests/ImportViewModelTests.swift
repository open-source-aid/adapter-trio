import AdapterTrio
import XCTest
@testable import YpsoKit

/// The two import screens, and the rule they share: a refusal is the error's
/// own sentence, whole and unextended.
@MainActor
final class SessionImportViewModelTests: XCTestCase {
    func testASuccessfulImportShowsTheSerialAndTheExposureWarning() async {
        let imported = expectation(description: "imported")
        let model = YpsoSessionImportViewModel(
            pump: PreviewYpsoPump(sessionResult: .success(PreviewYpsoPump.sessionFixture)),
            onImported: { _ in imported.fulfill() }
        )

        model.accept(link: URL(string: "trio://pump-session?v=1&d=AAAA")!)
        XCTAssertTrue(model.isImporting)
        await model.importTask?.value

        await fulfillment(of: [imported], timeout: 1)
        XCTAssertEqual(model.imported?.serial, PreviewYpsoPump.sessionFixture.serial)
        // A link has already passed through the system, so the warning is
        // not optional for this origin — and it is `SessionExposure`'s words.
        XCTAssertEqual(model.exposureWarning, SessionExposure.travelledThroughTheSystem.description)
    }

    func testAFileImportCarriesNoExposureWarning() async {
        let model = YpsoSessionImportViewModel(
            pump: PreviewYpsoPump(sessionResult: .success(PreviewYpsoPump.sessionFromFileFixture)),
            onImported: { _ in }
        )

        model.accept(file: URL(fileURLWithPath: "/tmp/pairing.trio-session"))
        await model.importTask?.value

        XCTAssertNotNil(model.imported)
        XCTAssertNil(model.exposureWarning)
    }

    /// The whole point of `RefusalText`: what is shown is `description`, not
    /// a rewrite of it, not a prefix, not a suffix.
    func testEveryRefusalSurfacesItsOwnDescriptionUnmodified() async {
        let errors: [SessionImportError] = [
            .notASession,
            .truncated,
            .corrupt,
            .unsupportedVersion(9),
            .malformed,
            .unknownDriver("ypso"),
            .wrongPump(expected: "1", found: "2"),
            .couldNotWrap,
            .couldNotStore,
            .engineDidNotPair(.unpaired),
            .couldNotConfirm,
            .alreadyImported
        ]

        for error in errors {
            let model = YpsoSessionImportViewModel(
                pump: PreviewYpsoPump(sessionResult: .failure(error)),
                onImported: { _ in XCTFail("a refused import must not be reported as imported") }
            )
            model.accept(file: URL(fileURLWithPath: "/tmp/pairing.trio-session"))
            await model.importTask?.value

            XCTAssertEqual(model.refusal, error.description)
        }
    }

    /// An error from outside this stack — a file-system error, a keychain
    /// `OSStatus` — is flattened rather than shown, because a string this
    /// code did not write may carry anything.
    func testAnErrorWithNoDescriptionOfItsOwnIsNotEchoed() async {
        struct OpaqueFailure: Error { let detail = "/Users/someone/Downloads/pairing.trio-session" }

        let model = YpsoSessionImportViewModel(
            pump: PreviewYpsoPump(sessionResult: .failure(OpaqueFailure())),
            onImported: { _ in }
        )
        model.accept(file: URL(fileURLWithPath: "/tmp/pairing.trio-session"))
        await model.importTask?.value

        let refusal = model.refusal ?? ""
        XCTAssertFalse(refusal.isEmpty)
        // Not Swift's reflection of the value, which would carry the path,
        // and not the type's name either.
        XCTAssertFalse(refusal.contains("/Users/someone"))
        XCTAssertFalse(refusal.contains("OpaqueFailure"))
        XCTAssertEqual(refusal, refusalText(for: OpaqueFailure()))
    }

    func testTheFileTypeComesFromTheHostRatherThanFromHere() {
        XCTAssertEqual(YpsoSessionImportViewModel.fileExtension, SessionFileType.fileExtension)
        XCTAssertEqual(YpsoSessionImportViewModel.fileTypeIdentifier, SessionFileType.typeIdentifier)
    }
}

import Foundation
import AdapterTrio
import XCTest
@testable import YpsoKit

@MainActor
final class PendoraHandoverTests: XCTestCase {
    private static let link = URL(string: "pendora://session?d=AAAA&k=BBBB")!

    private func decision(
        snapshot: YpsoPumpSnapshot,
        readiness: YpsoPairingReadiness = PreviewYpsoPump.readyToPair
    ) async -> PendoraDecision? {
        let model = PendoraHandoverViewModel(
            pump: PreviewYpsoPump(snapshots: [snapshot], readiness: readiness)
        )
        model.accept(link: Self.link)
        await model.task?.value
        if case let .confirm(decision) = model.prompt { return decision }
        return nil
    }

    func testAPumpThisPhoneDoesNotKnowIsAnAdd() async {
        let decision = await decision(snapshot: PreviewYpsoPump.unpairedSnapshot)
        XCTAssertEqual(decision?.kind, .add)
        XCTAssertEqual(decision?.serial, "10045678")
        XCTAssertNil(decision?.currentSerial)
        XCTAssertTrue(decision?.showsConfirm ?? false)
    }

    func testADifferentPumpIsAReplaceAndNamesTheOneItTakesOver() async {
        let decision = await decision(
            snapshot: YpsoPumpSnapshot(engineState: .paired, serial: 99_999_999)
        )
        XCTAssertEqual(decision?.kind, .replace)
        XCTAssertEqual(decision?.currentSerial, "99999999")
        XCTAssertTrue(decision?.isReplace ?? false)
    }

    func testTheSamePumpWithNoKeyFiledIsAnUpdate() async {
        let decision = await decision(
            snapshot: PreviewYpsoPump.pairedSnapshot,
            readiness: PreviewYpsoPump.missingServerKey
        )
        XCTAssertEqual(decision?.kind, .update)
    }

    func testTheSamePumpAlreadyKeyedIsAMessageWithNoConfirm() async {
        let decision = await decision(snapshot: PreviewYpsoPump.pairedSnapshot)
        XCTAssertEqual(decision?.kind, .alreadyAdded)
        XCTAssertFalse(decision?.showsConfirm ?? true)
        XCTAssertEqual(decision?.confirmButton, "")
    }

    func testConfirmingFilesTheKeyAndPairs() async {
        let pump = PreviewYpsoPump(snapshots: [PreviewYpsoPump.unpairedSnapshot])
        var paired = false
        let model = PendoraHandoverViewModel(pump: pump) { paired = true }

        model.accept(link: Self.link)
        await model.task?.value
        model.confirm()
        await model.task?.value

        XCTAssertEqual(pump.importedServerKeyLinks, [Self.link])
        XCTAssertEqual(model.status, .done)
        XCTAssertTrue(paired)
    }

    func testARefusedLinkIsShownAsItsOwnSentenceAndIsNotRetried() async {
        let model = PendoraHandoverViewModel(
            pump: PreviewYpsoPump(
                serverKeyResult: .failure(ServerKeyImportError.alreadyUsed),
                inspectResult: .success(PreviewYpsoPump.serverKeyFixture),
                snapshots: [PreviewYpsoPump.unpairedSnapshot]
            )
        )
        model.accept(link: Self.link)
        await model.task?.value
        model.confirm()
        await model.task?.value

        XCTAssertEqual(model.status, .failed(ServerKeyImportError.alreadyUsed.description, canRetry: false))
        model.retry()
        XCTAssertEqual(model.status, .failed(ServerKeyImportError.alreadyUsed.description, canRetry: false))
    }

    func testAnUnreadableLinkIsRefusedBeforeAnythingIsSpent() async {
        let pump = PreviewYpsoPump(inspectResult: .failure(ServerKeyImportError.severalPumpsInThisTransfer))
        let model = PendoraHandoverViewModel(pump: pump)

        model.accept(link: Self.link)
        await model.task?.value

        XCTAssertEqual(model.prompt, .refused(ServerKeyImportError.severalPumpsInThisTransfer.description))
        XCTAssertTrue(pump.importedServerKeyLinks.isEmpty)
        model.confirm()
        XCTAssertTrue(pump.importedServerKeyLinks.isEmpty, "a refused link has nothing to confirm")
    }

    /// An answer that never came back may have re-keyed the pump: no one-tap retry.
    func testAnUnresolvedPairingNeverOffersARetry() async {
        let model = PendoraHandoverViewModel(
            pump: PreviewYpsoPump(snapshots: [PreviewYpsoPump.unpairedSnapshot], pairResult: .unresolved)
        )
        model.accept(link: Self.link)
        await model.task?.value
        model.confirm()
        await model.task?.value

        guard case let .failed(_, canRetry) = model.status else { return XCTFail("expected a failure") }
        XCTAssertFalse(canRetry)
    }

    func testARetryPairsAgainWithoutSpendingTheLinkTwice() async {
        let pump = PreviewYpsoPump(
            snapshots: [PreviewYpsoPump.unpairedSnapshot],
            pairResult: .failed(.keyRejected)
        )
        let model = PendoraHandoverViewModel(pump: pump)

        model.accept(link: Self.link)
        await model.task?.value
        model.confirm()
        await model.task?.value
        guard case let .failed(_, canRetry) = model.status else { return XCTFail("expected a failure") }
        XCTAssertTrue(canRetry)

        model.retry()
        await model.task?.value

        XCTAssertEqual(pump.importedServerKeyLinks, [Self.link], "the link is spent once")
        XCTAssertEqual(pump.pairAttempts, 2)
    }

    func testABlockedPairingSaysWhatIsMissingAndDoesNotRetry() async {
        let model = PendoraHandoverViewModel(
            pump: PreviewYpsoPump(
                snapshots: [PreviewYpsoPump.unpairedSnapshot],
                pairResult: .notAttempted(.noPumpSelected)
            )
        )
        model.accept(link: Self.link)
        await model.task?.value
        model.confirm()
        await model.task?.value

        guard case let .failed(message, canRetry) = model.status else { return XCTFail("expected a failure") }
        XCTAssertFalse(canRetry)
        XCTAssertFalse(message.isEmpty)
    }

    func testCancellingClosesTheDrawer() async {
        let model = PendoraHandoverViewModel(pump: PreviewYpsoPump())
        model.accept(link: Self.link)
        await model.task?.value

        model.cancel()

        XCTAssertNil(model.prompt)
        XCTAssertEqual(model.status, .idle)
    }
}

import AdapterTrio
import XCTest
@testable import YpsoKit

@MainActor final class SettingsViewModelTests: XCTestCase {
    func testAPairedPumpRendersWhatItReported() async {
        let model = YpsoSettingsViewModel(
            pump: PreviewYpsoPump(snapshots: [PreviewYpsoPump.pairedSnapshot])
        )
        model.start()
        await model.watchTask?.value

        XCTAssertTrue(model.isPaired)
        XCTAssertEqual(model.engineStateText, EngineState.paired.ypsoDescription)
        XCTAssertTrue(model.reservoirText.contains("148"), model.reservoirText)
        XCTAssertEqual(model.batteryText, "72%")
        XCTAssertNotEqual(model.lastCommunicationText, YpsoFormat.noValue)
        XCTAssertFalse(model.deliveryIsUncertain)
    }

    /// A value the pump has not sent is said to be missing, never shown as
    /// zero — a zero reservoir is a reading, and a dangerous one to invent.
    func testAnUnreportedValueIsNotShownAsZero() async {
        let model = YpsoSettingsViewModel(
            pump: PreviewYpsoPump(snapshots: [YpsoPumpSnapshot(engineState: .paired, serial: 1)])
        )
        model.start()
        await model.watchTask?.value

        XCTAssertEqual(model.reservoirText, YpsoFormat.noValue)
        XCTAssertEqual(model.batteryText, YpsoFormat.noValue)
        XCTAssertEqual(model.lastCommunicationText, YpsoFormat.noValue)
    }

    func testAnUnpairedPumpIsStatedPlainly() async {
        let model = YpsoSettingsViewModel(
            pump: PreviewYpsoPump(snapshots: [PreviewYpsoPump.unpairedSnapshot])
        )
        model.start()
        await model.watchTask?.value

        XCTAssertFalse(model.isPaired)
        XCTAssertTrue(model.unpairedStatement.contains("not paired"))
        XCTAssertEqual(model.engineStateText, EngineState.unpaired.ypsoDescription)
    }

    func testUncertainDeliveryIsSurfacedAndSaysNothingWillBeRetried() async {
        let model = YpsoSettingsViewModel(
            pump: PreviewYpsoPump(snapshots: [PreviewYpsoPump.alarmingSnapshot])
        )
        model.start()
        await model.watchTask?.value

        XCTAssertTrue(model.deliveryIsUncertain)
        XCTAssertTrue(model.deliveryUncertainWarning.lowercased().contains("will not repeat"))
        XCTAssertEqual(model.alarms.count, 2)
    }

    func testUnpairingReportsBackOnceItHasHappened() async {
        let unpaired = expectation(description: "unpaired")
        let model = YpsoSettingsViewModel(
            pump: PreviewYpsoPump(snapshots: [PreviewYpsoPump.unpairedSnapshot]),
            snapshot: PreviewYpsoPump.pairedSnapshot,
            onUnpaired: { unpaired.fulfill() }
        )

        model.unpair()
        await model.unpairTask?.value

        await fulfillment(of: [unpaired], timeout: 1)
        XCTAssertFalse(model.isPaired)
        XCTAssertNil(model.refusal)
    }

    func testARefusedUnpairingShowsTheErrorsOwnWordsAndChangesNothing() async {
        let error = SessionImportError.couldNotStore
        let model = YpsoSettingsViewModel(
            pump: PreviewYpsoPump(unpairResult: .failure(error), snapshots: [PreviewYpsoPump.pairedSnapshot]),
            snapshot: PreviewYpsoPump.pairedSnapshot,
            onUnpaired: { XCTFail("a refused removal must not be reported as done") }
        )

        model.unpair()
        await model.unpairTask?.value

        XCTAssertEqual(model.refusal, error.description)
        XCTAssertTrue(model.isPaired)
    }
}

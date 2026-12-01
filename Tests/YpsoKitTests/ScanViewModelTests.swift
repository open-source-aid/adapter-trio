import AdapterTrio
import XCTest
@testable import YpsoKit

/// The scan screen's state machine. The one thing worth asserting about the
/// list is what it does *not* do: no filtering, no re-matching, no dropping
/// of an advertisement the driver claimed.
@MainActor final class ScanViewModelTests: XCTestCase {
    func testListsEveryAdvertisementTheDriverClaimed() async {
        let pump = PreviewYpsoPump()
        let model = YpsoScanViewModel(pump: pump, onSelected: { _ in })

        model.startScanning()
        await model.scanTask?.value

        XCTAssertEqual(model.pumps.count, PreviewYpsoPump.discoveredFixtures.count)
        // Including the one that advertised no name: the driver claimed it,
        // so it is listed, with a placeholder rather than an exclusion.
        XCTAssertTrue(model.pumps.contains { $0.advertisedName == nil })
    }

    func testReAdvertisementUpdatesInPlaceRatherThanAppending() async {
        let same = PreviewYpsoPump.discovered(name: "YpsoPump 10155555", address: [1, 2, 3, 4, 5, 6])
        let again = PreviewYpsoPump.discovered(name: "YpsoPump 10155555", address: [1, 2, 3, 4, 5, 6], rssi: -40)
        let model = YpsoScanViewModel(pump: PreviewYpsoPump(discovered: [same, again]), onSelected: { _ in })

        model.startScanning()
        await model.scanTask?.value

        XCTAssertEqual(model.pumps.count, 1)
        XCTAssertEqual(model.pumps.first?.advertisement.rssi, -40)
    }

    func testSelectingReportsTheChosenPumpOnce() async {
        let chosen = expectation(description: "selected")
        let model = YpsoScanViewModel(pump: PreviewYpsoPump()) { _ in chosen.fulfill() }

        model.startScanning()
        await model.scanTask?.value
        model.select(model.pumps[0])
        await model.selectTask?.value

        await fulfillment(of: [chosen], timeout: 1)
        XCTAssertNil(model.refusal)
        XCTAssertNil(model.selecting)
    }

    func testARefusedSelectionShowsTheErrorsOwnWords() async {
        let error = SessionImportError.unknownDriver("ypso")
        let model = YpsoScanViewModel(
            pump: PreviewYpsoPump(selectResult: .failure(error)),
            onSelected: { _ in XCTFail("must not report a pump that was refused") }
        )

        model.startScanning()
        await model.scanTask?.value
        model.select(model.pumps[0])
        await model.selectTask?.value

        XCTAssertEqual(model.refusal, error.description)
    }

    func testAnUnlinkedDriverIsSaidPlainlyRatherThanShownAsAnEmptyList() {
        let model = YpsoScanViewModel(
            pump: PreviewYpsoPump(driverInfo: nil, discovered: []),
            onSelected: { _ in }
        )
        XCTAssertFalse(model.driverIsLinked)
        model.startScanning()
        XCTAssertFalse(model.isScanning)
    }
}

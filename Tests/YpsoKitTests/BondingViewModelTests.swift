import AdapterTrio
import XCTest
@testable import YpsoKit

/// Bonding is the screen that has to be honest about how little it knows.
@MainActor final class BondingViewModelTests: XCTestCase {
    func testFollowsTheTransportThroughToBonded() async {
        let bonded = expectation(description: "bonded")
        let model = YpsoBondingViewModel(
            pump: PreviewYpsoPump(bonding: [.pairing, .bonded]),
            onBonded: { bonded.fulfill() }
        )

        model.start()
        await model.watchTask?.value

        XCTAssertEqual(model.state, .bonded)
        XCTAssertTrue(model.isBonded)
        await fulfillment(of: [bonded], timeout: 1)
    }

    func testAFailureIsNotReportedAsSuccess() async {
        let model = YpsoBondingViewModel(
            pump: PreviewYpsoPump(bonding: [.pairing, .failed(.notCompleted)]),
            onBonded: { XCTFail("a failed pairing must never be reported as bonded") }
        )

        model.start()
        await model.watchTask?.value

        XCTAssertEqual(model.failure, .notCompleted)
        XCTAssertFalse(model.isBonded)
    }

    func testTheScreenNeverAsksForTheCodeItself() async {
        let model = YpsoBondingViewModel(
            pump: PreviewYpsoPump(initialBonding: .pairing, bonding: [.pairing]),
            onBonded: {}
        )
        model.start()
        await model.watchTask?.value

        XCTAssertTrue(model.isPairing)
        // The instruction has to send the user to the pump, because iOS owns
        // the dialog and this app cannot type into it.
        XCTAssertTrue(model.explanation.lowercased().contains("pump"))
        XCTAssertTrue(model.explanation.lowercased().contains("code"))
    }

    func testEveryFailureHasItsOwnMessage() {
        let failures: [BondingFailure] = [.notCompleted, .peerForgotBond, .tooManyPairedDevices, .linkLost]
        let messages = failures.map(YpsoBondingViewModel.explanation(of:))

        XCTAssertEqual(Set(messages).count, failures.count, "each failure needs a message of its own")
        for message in messages {
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testNotCompletedSaysTheThreeOutcomesCannotBeToldApart() {
        let message = YpsoBondingViewModel.explanation(of: .notCompleted).lowercased()
        // The honest part: a cancelled dialog, a wrong code and a pump that
        // gave up waiting all arrive as one CoreBluetooth code.
        XCTAssertTrue(message.contains("wrong code"))
        XCTAssertTrue(message.contains("dismiss"))
        XCTAssertTrue(message.contains("give up waiting") || message.contains("timed out"))
        XCTAssertTrue(message.contains("cannot tell them apart"))
    }
}

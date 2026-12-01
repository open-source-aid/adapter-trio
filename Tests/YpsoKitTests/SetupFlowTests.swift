import Foundation
import AdapterTrio
import XCTest
@testable import YpsoKit

/// The flow's own link intake.
///
/// A pairing and a server key both arrive as a URL from outside the app, and
/// the flow is what spends one: the screens import through the driver's
/// environment, which holds the app's single `OneShotLinks`. `YpsoSetupFlowView`
/// registers `.onOpenURL` and routes to `YpsoSetupCoordinator.accept(url:)`;
/// what can be tested without a view hierarchy is everything from `accept`
/// down, which is where the routing and the single-offer rule live.
@MainActor
final class SetupFlowLinkTests: XCTestCase {
    private static let sessionLink = URL(string: "trio://pump-session?v=1&d=AAAA")!
    private static let serverKeyLink = URL(string: "pendora://session?d=AAAA&k=BBBB")!

    /// One delivery, one offer to the importer — which is where the link is
    /// burned. Not two, because there is exactly one import path.
    func testASessionLinkReachesTheImportExactlyOnce() async {
        let pump = PreviewYpsoPump()
        let coordinator = YpsoSetupCoordinator(pump: pump)

        coordinator.accept(url: Self.sessionLink)
        await coordinator.sessionImportViewModel.importTask?.value

        XCTAssertEqual(
            pump.importedSessionSources,
            [.link(Self.sessionLink)],
            "the link reaches the importer once, as a link, unchanged"
        )
        XCTAssertEqual(
            coordinator.path.first,
            .sessionImport,
            "and the screen that handles it is where the flow went"
        )
    }

    /// The same URL arriving twice while the first import is still running is
    /// one link, not two: a second offer of a link already in flight would be
    /// a second chance at a one-shot secret.
    func testTheSameLinkArrivingTwiceIsOfferedOnce() async {
        let pump = PreviewYpsoPump()
        let coordinator = YpsoSetupCoordinator(pump: pump)

        coordinator.accept(url: Self.sessionLink)
        coordinator.accept(url: Self.sessionLink)
        await coordinator.sessionImportViewModel.importTask?.value

        XCTAssertEqual(pump.importedSessionSources.count, 1)
        XCTAssertEqual(coordinator.path.filter { $0 == .sessionImport }.count, 1, "and the screen is pushed once")
    }

    /// A Pendora link raises the hand-over drawer: nothing is spent until the
    /// person confirms, and the drawer names the pump from the link itself.
    func testAPendoraLinkRaisesTheHandoverDrawerAndSpendsNothingYet() async {
        let pump = PreviewYpsoPump()
        let coordinator = YpsoSetupCoordinator(pump: pump)

        coordinator.accept(url: Self.serverKeyLink)
        await coordinator.handover.task?.value

        XCTAssertTrue(coordinator.path.isEmpty, "no screen was pushed")
        XCTAssertEqual(coordinator.handover.prompt?.serial, "10045678")
        XCTAssertEqual(pump.inspectedServerKeyLinks, [Self.serverKeyLink])
        XCTAssertTrue(pump.importedServerKeyLinks.isEmpty, "nothing is filed before the person confirms")
        XCTAssertTrue(pump.importedSessionSources.isEmpty, "and it is not offered as a pairing either")

        coordinator.handover.confirm()
        await coordinator.handover.task?.value

        XCTAssertEqual(pump.importedServerKeyLinks, [Self.serverKeyLink])
    }
}

/// Where a link that arrived *before* the flow existed takes the user.
///
/// This is the case `onOpenURL` cannot cover: tapping a pairing link opens the
/// app, and by the time any setup screen is on screen the URL has already been
/// delivered. The app holds it and the flow claims it as it opens — and lands
/// on the step that spends it, not on a scan it does not need.
@MainActor
final class WaitingLinkTests: XCTestCase {
    private static let sessionLink = URL(string: "trio://pump-session?v=1&d=AAAA")!
    private static let serverKeyLink = URL(string: "pendora://session?d=AAAA&k=BBBB")!

    func testAWaitingPairingLinkOpensTheFlowAtTheImportStep() async {
        let pump = PreviewYpsoPump(waitingLink: Self.sessionLink)
        let coordinator = YpsoSetupCoordinator(pump: pump)

        await coordinator.claimWaitingLink()
        await coordinator.sessionImportViewModel.importTask?.value

        XCTAssertEqual(coordinator.root, .sessionImport, "the import is where the flow opens")
        XCTAssertFalse(coordinator.path.contains(.scan), "and no scan was asked for: the import needed no radio")
        XCTAssertFalse(coordinator.path.contains(.bonding), "nor a bond")
        XCTAssertEqual(
            pump.importedSessionSources,
            [.link(Self.sessionLink)],
            "the link reached the one import, unchanged"
        )
    }

    /// A key link waiting when the flow opens raises the drawer, not a screen.
    func testAWaitingKeyLinkRaisesTheDrawer() async {
        let pump = PreviewYpsoPump(waitingLink: Self.serverKeyLink)
        let coordinator = YpsoSetupCoordinator(pump: pump)

        await coordinator.claimWaitingLink()
        await coordinator.handover.task?.value

        // The drawer *is* the root: a transfer names its pump, so there is
        // nothing to scan for and nothing to choose.
        XCTAssertEqual(coordinator.root, .handover)
        XCTAssertTrue(coordinator.path.isEmpty)
        XCTAssertEqual(coordinator.handover.prompt?.serial, "10045678")
        XCTAssertTrue(pump.importedServerKeyLinks.isEmpty, "nothing is filed before the person confirms")
    }

    /// A pump Trio already has opens the flow at its settings — and a link
    /// still takes it to the import, against *that* manager.
    func testALinkReachesAFlowOpenedForAPumpThatIsAlreadyConfigured() async {
        let pump = PreviewYpsoPump(waitingLink: Self.sessionLink)
        let coordinator = YpsoSetupCoordinator(pump: pump, startingAt: .settings)

        await coordinator.claimWaitingLink()
        await coordinator.sessionImportViewModel.importTask?.value

        XCTAssertEqual(coordinator.root, .sessionImport)
        XCTAssertEqual(pump.importedSessionSources, [.link(Self.sessionLink)])
    }

    /// With nothing waiting, nothing changes: the flow opens where it was
    /// told to and no import is offered one.
    func testNoWaitingLinkLeavesTheFlowWhereItStarted() async {
        let pump = PreviewYpsoPump()
        let coordinator = YpsoSetupCoordinator(pump: pump)

        await coordinator.claimWaitingLink()

        XCTAssertEqual(coordinator.root, .scan)
        XCTAssertTrue(pump.importedSessionSources.isEmpty)
    }

    /// Burn-once, at the boundary this package owns: one link is handed over
    /// once however many flows ask for it, so a second flow cannot replay it.
    func testALinkIsClaimedOnceHoweverManyFlowsOpen() async {
        let pump = PreviewYpsoPump(waitingLink: Self.sessionLink)

        let first = YpsoSetupCoordinator(pump: pump)
        await first.claimWaitingLink()
        await first.sessionImportViewModel.importTask?.value

        let second = YpsoSetupCoordinator(pump: pump)
        await second.claimWaitingLink()
        await second.sessionImportViewModel.importTask?.value

        XCTAssertEqual(pump.importedSessionSources.count, 1, "one link, one offer to the importer")
        XCTAssertEqual(second.root, .scan, "the second flow was given nothing, and says so by opening normally")
        XCTAssertEqual(pump.waitingLinkClaims, 2)
    }
}

/// What the flow does and does not ask for again.
@MainActor
final class SetupSequencingTests: XCTestCase {
    /// The phone is bonded with this pump. iOS said so, so the flow does not
    /// stop to ask for work that is done.
    func testABondedPumpIsNotAskedToBondAgain() async {
        let coordinator = YpsoSetupCoordinator(pump: PreviewYpsoPump(initialBonding: .bonded))

        coordinator.pumpChosen()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(coordinator.path, [.sessionImport], "bonding is skipped, not hidden")
    }

    /// `.unknown` is not "unbonded": iOS cannot be asked whether a bond
    /// exists. So the bonding screen is shown — and it is not a dead end.
    func testAnUnknownBondIsShownAndDoesNotBlock() async {
        let pump = PreviewYpsoPump(initialBonding: .unknown)
        let coordinator = YpsoSetupCoordinator(pump: pump)

        coordinator.pumpChosen()
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(coordinator.path, [.bonding])

        coordinator.bondingViewModel.start()
        await coordinator.bondingViewModel.watchTask?.value
        XCTAssertTrue(coordinator.bondingViewModel.canContinueUnconfirmed)

        coordinator.bondingViewModel.continueUnconfirmed()
        XCTAssertEqual(coordinator.path, [.bonding, .sessionImport])
    }

    /// A failure is a thing to fix, and is not walked past.
    func testAFailedBondIsNotSomethingToCarryOnFrom() async {
        let model = YpsoBondingViewModel(
            pump: PreviewYpsoPump(initialBonding: .failed(.notCompleted)),
            onBonded: { XCTFail("a failed bond is not a settled one") }
        )

        model.start()
        await model.watchTask?.value

        XCTAssertFalse(model.canContinueUnconfirmed)
        model.continueUnconfirmed()
    }

}

/// The serial the flow knows, once something has established it.
@MainActor
final class FlowSerialTests: XCTestCase {
    func testAScannedPumpsAdvertisedSerialIsCarriedForward() {
        let coordinator = YpsoSetupCoordinator(pump: PreviewYpsoPump())

        coordinator.carryForward(serialFrom: "YpsoPump 10045678")

        XCTAssertEqual(coordinator.pumpSerial, "10045678")
    }

    func testAConfiguredPumpsSerialIsReadAsTheFlowOpens() async {
        let coordinator = YpsoSetupCoordinator(pump: PreviewYpsoPump(), startingAt: .settings)

        await coordinator.begin()

        XCTAssertEqual(coordinator.pumpSerial, "10045678")
    }
}

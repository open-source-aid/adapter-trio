import Foundation
@testable import LoopKit
import PumpHostKit
@testable import TrioPumpAdapter
import XCTest

/// The two outcomes that must never be confused, and the two states that must
/// never be a crash.
@MainActor final class SafetyTests: XCTestCase {
    // MARK: - Unknown

    func testUnknownOutcomeBecomesUncertainDeliveryAndIsNeverRetried() async {
        // A write that times out during a bolus. The pump may have started
        // delivering; the host cannot tell.
        let rig = TestRig(scripts: [.bolus: TestDriver.script { _ in .unknown }])
        rig.transport.faultsByStep[0] = .timeout
        await rig.settle()
        rig.reportDeviceInfo()

        let error = await rig.manager.bolus(units: 2.0)

        XCTAssertTrue(isUncertainDelivery(error), "an unknown outcome is uncertainDelivery, not a failure")
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain, "the status carries it too")
        XCTAssertTrue(rig.manager.rawState["deliveryIsUncertain"] as? Bool ?? false, "and it survives a relaunch")

        // Exactly one write. Nothing in the adapter sent it again — not on the
        // timeout, not after it.
        XCTAssertEqual(rig.writes, 1, "a delivering command is never retried automatically")
    }

    func testUncertainDeliveryIsNotSafeToResubmit() {
        XCTAssertFalse(CommandResult.uncertain.isSafeToResubmit)
        XCTAssertTrue(CommandResult.uncertain.isDeliveryUncertain)
        XCTAssertEqual(
            CommandResult.uncertain.pumpManagerError?.errorDescription,
            PumpManagerError.uncertainDelivery.errorDescription
        )
    }

    func testUncertainDeliveryIsClearedOnlyByTheEngine() async {
        let rig = TestRig(scripts: [.bolus: TestDriver.script { _ in .unknown }])
        rig.transport.faultsByStep[0] = .timeout
        await rig.settle()
        rig.reportDeviceInfo()
        _ = await rig.manager.bolus(units: 2.0)
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)

        // A status read in which the engine says delivery is no longer
        // uncertain is the only thing that clears it.
        rig.manager.apply(pumpStatus: PumpStatus(
            therapy: .runningState,
            batteryPercent: 80,
            reservoirMilliunits: 150_000,
            basalMilliunitsPerHour: 1000,
            clockLocalSeconds: nil,
            deliveryUncertain: false,
            alarms: []
        ))
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain)
    }

    // MARK: - Refused

    func testRefusedMeansNothingWasSentAndIsSafeToResubmit() async {
        // The engine refuses: it is busy with something else. Nothing is sent.
        let (rig, engine) = TestRig.refusing(
            scripts: [.tempBasal: TestDriver.script { _ in .completed(report: .done) }]
        )
        engine.refusal = .busy
        await rig.settle()
        rig.reportDeviceInfo()

        let refused = await rig.manager.tempBasal(unitsPerHour: 1.0, duration: 1800)
        XCTAssertEqual(adapterError(refused), .refused(.busy))
        XCTAssertEqual(rig.writes, 0, "a refusal means nothing reached the pump")
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain, "a refusal never makes delivery uncertain")

        // Safe to submit again once the reason is gone — which is the whole
        // difference from `unknown`.
        engine.refusal = nil
        let accepted = await rig.manager.tempBasal(unitsPerHour: 1.0, duration: 1800)
        XCTAssertNil(accepted)
        XCTAssertEqual(rig.writes, 1)
    }

    func testARateAboveTheCeilingIsFlooredDownNeverUp() async {
        // `Bounds::floor` clamps to the highest supported value at or below
        // the request, so 20 U/h on a 15 U/h pump becomes 15 U/h — under the
        // request. It is not rounded up and it is not refused.
        let rig = TestRig(scripts: [.tempBasal: TestDriver.script { _ in .completed(report: .done) }])
        await rig.settle()
        rig.reportDeviceInfo()

        let error = await rig.manager.tempBasal(unitsPerHour: 20, duration: 1800)
        XCTAssertNil(error)
        XCTAssertEqual(rig.manager.roundToSupportedBasalRate(unitsPerHour: 20), 15.0)
    }

    func testRefusalsAreSafeToResubmitAndUnknownIsNot() {
        for refusal in [Refusal.busy, .notRunning, .outOfLimits, .notBuilt, .unsupported] {
            XCTAssertTrue(CommandResult.refused(refusal).isSafeToResubmit, "\(refusal)")
            XCTAssertFalse(CommandResult.refused(refusal).isDeliveryUncertain, "\(refusal)")
        }
        XCTAssertFalse(CommandResult.uncertain.isSafeToResubmit)
    }

    // MARK: - Unpaired

    func testUnpairedPumpIsAStateNotAnError() async {
        let rig = TestRig(engineState: .unpaired)
        await rig.settle()

        XCTAssertEqual(rig.manager.pumpPairingState, .unpaired)
        XCTAssertFalse(rig.manager.isOnboarded)

        let error = await rig.manager.bolus(units: 1.0)
        XCTAssertEqual(adapterError(error), .notPaired)
        XCTAssertEqual(rig.writes, 0, "nothing is sent to a pump there is no session for")
        XCTAssertTrue(adapterError(error)!.isSafeToResubmit)
        // It says what to do about it, because retrying is not the answer.
        XCTAssertNotNil(adapterError(error)?.recoverySuggestion)
    }

    func testStatusSyncOnAnUnpairedPumpDoesNotTouchTheRadio() async {
        let rig = TestRig(engineState: .unpaired)
        await rig.settle()

        let lastSync = await withCheckedContinuation { (continuation: CheckedContinuation<Date?, Never>) in
            rig.manager.ensureCurrentPumpData { continuation.resume(returning: $0) }
        }
        XCTAssertNil(lastSync)
        XCTAssertEqual(rig.bleOperations.count, 0)
    }

    // MARK: - Delivery off

    func testBolusOnAStatusOnlyBuildIsRefusedNotDropped() async {
        let rig = TestRig(delivery: false)
        await rig.settle()
        rig.reportDeviceInfo()

        XCTAssertFalse(rig.manager.deliveryCapability.canDeliver)
        XCTAssertTrue(rig.manager.deliveryCapability.canStop, "stopping must work when starting does not")

        let error = await rig.manager.bolus(units: 2.0)

        // Legible, not a crash and not a silent success.
        XCTAssertEqual(adapterError(error), .notBuilt(.bolus))
        XCTAssertNotNil(adapterError(error)?.errorDescription)
        XCTAssertEqual(rig.writes, 0)
        XCTAssertFalse(rig.manager.status.deliveryIsUncertain)

        // And the host never saw it, so no contract violation was recorded: a
        // build without a feature is not a driver bug.
        let violations = await rig.session.currentViolations()
        XCTAssertTrue(violations.isEmpty)
    }

    func testTempBasalAndProfileWriteAreAlsoRefusedOnAStatusOnlyBuild() async {
        let rig = TestRig(delivery: false)
        await rig.settle()
        rig.reportDeviceInfo()

        let tempBasalError = await rig.manager.tempBasal(unitsPerHour: 1, duration: 1800)
        XCTAssertEqual(adapterError(tempBasalError), .notBuilt(.tempBasal))

        let scheduleError = await withCheckedContinuation { (
            continuation: CheckedContinuation<UncheckedSendable<Error?>, Never>
        ) in
            rig.manager.syncBasalRateSchedule(items: [RepeatingScheduleValue(startTime: 0, value: 1.0)]) { result in
                if case let .failure(error) = result {
                    continuation.resume(returning: UncheckedSendable(error))
                } else {
                    continuation.resume(returning: UncheckedSendable(nil))
                }
            }
        }.value
        XCTAssertEqual(adapterError(scheduleError), .notBuilt(.setBasalProfile))
        XCTAssertEqual(rig.writes, 0)
    }

    func testSuspendStillWorksOnAStatusOnlyBuild() async {
        let rig = TestRig(delivery: false, scripts: [.suspend: TestDriver.script { _ in .completed(report: .done) }])
        await rig.settle()
        rig.reportDeviceInfo()

        let suspendError = await rig.manager.suspend()
        XCTAssertNil(suspendError)
        XCTAssertEqual(rig.writes, 1)
    }
}

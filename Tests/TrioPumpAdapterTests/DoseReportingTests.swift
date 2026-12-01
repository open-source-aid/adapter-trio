import Foundation
import HealthKit
@testable import LoopKit
import PumpHostKit
@testable import TrioPumpAdapter
import XCTest

// LoopKit's dose-reporting contract, as this adapter keeps it: a date that
// advances on every sync, one mutable dose with one identity for its whole
// life, a cancellation that says how much was delivered, and a dose the pump's
// own history closes after a link loss.

/// One `hasNewPumpEvents` call, as the delegate saw it.
struct RecordedSync: @unchecked Sendable {
    let events: [NewPumpEvent]
    let lastReconciliation: Date?
    let replacePendingEvents: Bool
}

/// A `PumpManagerDelegate` that records and accepts everything.
///
/// Lock-guarded rather than actor-isolated: the delegate is called from the
/// manager's own queue, and the tests read it from theirs.
final class RecordingDelegate: PumpManagerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    // The protocol carries main-actor isolation; the lock is what actually
    // guards this, and the delegate is called off the main actor.
    nonisolated(unsafe) private var _syncs: [RecordedSync] = []

    nonisolated var syncs: [RecordedSync] { lock.withLock { _syncs } }
    nonisolated var doses: [DoseEntry] { syncs.flatMap { $0.events.compactMap(\.dose) } }

    nonisolated func pumpManager(
        _: PumpManager,
        hasNewPumpEvents events: [NewPumpEvent],
        lastReconciliation: Date?,
        replacePendingEvents: Bool,
        completion: @escaping (Error?) -> Void
    ) {
        lock.withLock {
            _syncs.append(RecordedSync(
                events: events,
                lastReconciliation: lastReconciliation,
                replacePendingEvents: replacePendingEvents
            ))
        }
        completion(nil)
    }

    // MARK: - Everything else, doing nothing

    nonisolated func pumpManagerBLEHeartbeatDidFire(_: PumpManager) {}
    nonisolated func pumpManagerMustProvideBLEHeartbeat(_: PumpManager) -> Bool { false }
    nonisolated func pumpManagerWantsDeletion(_: PumpManager) async {}
    nonisolated func pumpManagerPumpWasReplaced(_: PumpManager) {}
    nonisolated func pumpManager(_: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents _: Bool) {}
    nonisolated func pumpManager(_: PumpManager, didError _: PumpManagerError) {}
    nonisolated func pumpManager(
        _: PumpManager,
        didReadReservoirValue _: Double,
        at _: Date,
        completion _: @escaping (Result<(newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool), Error>) -> Void
    ) {}
    nonisolated func pumpManager(_: PumpManager, didAdjustPumpClockBy _: TimeInterval) {}
    nonisolated func pumpManagerDidUpdateState(_: PumpManager) {}
    nonisolated func pumpManager(
        _: PumpManager,
        didRequestBasalRateScheduleChange _: BasalRateSchedule,
        completion: @escaping (Error?) -> Void
    ) { completion(nil) }
    nonisolated func pumpManager(_: PumpManager, didUpdate _: PumpManagerStatus, oldStatus _: PumpManagerStatus) {}
    nonisolated func deviceManager(
        _: DeviceManager,
        logEventForDeviceIdentifier _: String?,
        type _: DeviceLogEntryType,
        message _: String,
        completion _: ((Error?) -> Void)?
    ) {}
    nonisolated func deviceManagerControlDidBecomeReady(_: DeviceManager) {}
    nonisolated var detectedSystemTimeOffset: TimeInterval { 0 }

    func startDateToFilterNewPumpEvents(for _: PumpManager) -> Date { .distantPast }
    var automaticDosingEnabled: Bool { true }
    var automatedTreatmentState: AutomatedTreatmentState? { nil }

    func issueAlert(_: Alert) async {}
    func retractAlert(identifier _: Alert.Identifier) async {}
    func doesIssuedAlertExist(identifier _: Alert.Identifier) async throws -> Bool { false }
    func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func recordRetractedAlert(_: Alert, at _: Date) async throws {}
}

/// An engine that takes a bolus and then says nothing more about it — the
/// shape of a link lost mid-delivery. A stop ends it with what was actually
/// delivered, on the *bolus command's* own finish. History can be loaded for
/// the reconnect case.
final class InFlightBolusEngine: PumpEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var nextId: UInt32 = 0
    private var queued: [Event] = []
    private var bolusId: UInt32?
    private var requested: UInt32 = 0

    /// Every command kind submitted, in order. A retry would show up here.
    private var _submitted: [CommandKind] = []
    var submitted: [CommandKind] { lock.withLock { _submitted } }

    /// What a stop reports the bolus delivered.
    var deliveredOnStop: UInt32 = 0
    /// What the next history read answers.
    var history: [HistoryEntry] = []
    /// When true, the bolus finishes on its own instead of hanging.
    var finishesImmediately = false

    func `guard`(command _: Command) throws -> Refusal? { nil }

    func submit(command: Command) throws -> UInt32 {
        lock.withLock {
            nextId += 1
            let id = nextId
            _submitted.append(command.kind ?? .unrecognized)
            queued.append(.started(id: id))
            switch command {
            case let .bolus(milliunits):
                requested = milliunits
                bolusId = id
                if finishesImmediately {
                    queued.append(.finished(id: id, outcome: .completed(report: .delivered(milliunits: milliunits))))
                }
            case .readHistory:
                queued.append(.finished(id: id, outcome: .completed(report: .history(
                    entries: history,
                    newest: history.map(\.sequence).max() ?? 0
                ))))
            case .status:
                queued.append(.finished(id: id, outcome: .completed(report: .status(status: PumpStatus(
                    therapy: .runningState,
                    batteryPercent: 80,
                    reservoirMilliunits: 150_000,
                    basalMilliunitsPerHour: 1000,
                    clockLocalSeconds: nil,
                    deliveryUncertain: false,
                    alarms: []
                )))))
            default:
                queued.append(.finished(id: id, outcome: .completed(report: .done)))
            }
            return id
        }
    }

    func stop() -> UInt32 {
        lock.withLock {
            nextId += 1
            let id = nextId
            if let bolusId {
                // The amount lives on the command that was delivering, not on
                // the stop.
                queued.append(.finished(id: bolusId, outcome: .approximated(approximation: .bolus(
                    requestedMilliunits: requested,
                    deliveredMilliunits: deliveredOnStop,
                    seconds: 30
                ))))
                self.bolusId = nil
            }
            queued.append(.finished(id: id, outcome: .completed(report: .done)))
            return id
        }
    }

    func handleCompletion(id _: UInt32, completion _: Completion) throws {}
    func handleTimeout(nowMillis _: UInt64) {}
    func handleWallClock(unixMillis _: UInt64) {}
    func handleLinkLost() {}
    func handleNotification(notification _: PumpNotification) {}
    func pollAction() -> Action? { nil }
    func pollEvent() -> Event? { lock.withLock { queued.isEmpty ? nil : queued.removeFirst() } }
    func pollTimeout() -> UInt64? { nil }
    func state() -> EngineState { .paired }
    func therapy() -> TherapyState { .runningState }
}

@MainActor final class DoseReportingTests: XCTestCase {
    private func rig(engine: InFlightBolusEngine) async -> (TestRig, RecordingDelegate) {
        let rig = TestRig(engine: engine)
        let delegate = RecordingDelegate()
        rig.manager.pumpManagerDelegate = delegate
        await rig.settle()
        rig.reportDeviceInfo()
        return (rig, delegate)
    }

    /// The persisted record of the dose the pump may still be delivering.
    private func inFlight(_ manager: TrioPumpManager) -> [String: Any]? {
        (manager.rawState["commandedDoses"] as? [[String: Any]])?.first { $0["finishedDate"] == nil }
    }

    private func sync(_ rig: TestRig) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            rig.manager.ensureCurrentPumpData { _ in continuation.resume() }
        }
        // The status answers first and history is walked in the background, so
        // what history reported is only there once that walk is done.
        await rig.manager.historySyncCompleted()
    }

    private func bolusEntry(
        sequence: UInt32,
        at date: Date,
        requested: UInt32,
        delivered: UInt32
    ) -> HistoryEntry {
        HistoryEntry(
            sequence: sequence,
            unixMillis: UInt64(date.timeIntervalSince1970 * 1000),
            pumpLocalSeconds: nil,
            event: .bolus(
                kind: .normal,
                requestedMilliunits: requested,
                deliveredMilliunits: delivered,
                seconds: 30,
                automatic: false,
                inProgress: false,
                emulated: false
            ),
            raw: Data()
        )
    }

    // MARK: - 1. Every sync publishes a reconciliation date

    func testAnEmptySyncStillAdvancesLastReconciliation() async {
        let engine = InFlightBolusEngine()
        let (rig, delegate) = await rig(engine: engine)

        let before = Date()
        await sync(rig)

        guard let recorded = delegate.syncs.last else {
            return XCTFail("a sync with no new doses must still reach the delegate")
        }
        XCTAssertTrue(recorded.events.isEmpty, "there was nothing new to report")
        guard let reconciliation = recorded.lastReconciliation else {
            return XCTFail("the advancing date is how Loop learns delivery is accounted for")
        }
        XCTAssertGreaterThanOrEqual(reconciliation, before)
        XCTAssertEqual(rig.manager.rawState["lastReconciliation"] as? Date, reconciliation)

        // And again, further on.
        let first = reconciliation
        await sync(rig)
        XCTAssertGreaterThanOrEqual(delegate.syncs.last?.lastReconciliation ?? .distantPast, first)
    }

    // MARK: - 2. One mutable dose, one identity

    func testAnInFlightBolusIsReportedMutableAndKeepsOneIdentity() async {
        let engine = InFlightBolusEngine()
        let (rig, delegate) = await rig(engine: engine)

        // The pump takes the bolus and then goes quiet.
        let error = await rig.manager.bolus(units: 2.0)
        XCTAssertTrue(isUncertainDelivery(error), "a command that never reported is uncertain, never a failure")

        guard let registered = delegate.syncs.first(where: { $0.events.contains { $0.dose?.isMutable == true } }),
              let pending = registered.events.first(where: { $0.dose?.isMutable == true })
        else { return XCTFail("the dose must be registered before contact can be lost") }
        XCTAssertFalse(registered.replacePendingEvents, "registering a dose must not disturb other pending delivery")
        XCTAssertEqual(pending.dose?.programmedUnits, 2.0)

        let identity = pending.raw
        XCTAssertEqual(pending.dose?.syncIdentifier, identity.hexadecimalString, "the identity comes from `raw`")
        XCTAssertEqual(
            inFlight(rig.manager)?["identifier"] as? String,
            String(data: identity, encoding: .utf8),
            "and it is persisted, so it survives a relaunch"
        )

        // Re-reported on every sync, byte for byte the same.
        await sync(rig)
        guard let resync = delegate.syncs.last else { return XCTFail("no sync") }
        XCTAssertTrue(resync.replacePendingEvents, "a sync carries the complete set of pending delivery")
        let reported = resync.events.filter { $0.dose?.type == .bolus }
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(reported.first?.raw, identity)
        XCTAssertEqual(reported.first?.dose?.isMutable, true)

        // The date never jumps over a dose that is not accounted for yet.
        XCTAssertEqual(resync.lastReconciliation, inFlight(rig.manager)?["startDate"] as? Date)

        // One submission. Nothing resubmitted it.
        XCTAssertEqual(engine.submitted.filter { $0 == .bolus }.count, 1)
    }

    // MARK: - 3. A cancellation reports what was delivered

    func testCancellingABolusReportsTheDeliveredAmountUnderTheSameIdentity() async {
        let engine = InFlightBolusEngine()
        engine.deliveredOnStop = 1250
        let (rig, delegate) = await rig(engine: engine)

        _ = await rig.manager.bolus(units: 2.0)
        guard let identity = delegate.events(mutableBolus: true).last?.raw else {
            return XCTFail("the dose must be reported before it can be cancelled")
        }

        let cancelled = await withCheckedContinuation { (
            continuation: CheckedContinuation<UncheckedSendable<DoseEntry?>, Never>
        ) in
            rig.manager.cancelBolus { result in
                if case let .success(dose) = result {
                    continuation.resume(returning: UncheckedSendable(dose))
                } else {
                    continuation.resume(returning: UncheckedSendable(nil))
                }
            }
        }.value

        guard let cancelled else { return XCTFail("the amount is on the bolus command's own finish") }
        XCTAssertEqual(cancelled.deliveredUnits, 1.25)
        XCTAssertEqual(cancelled.programmedUnits, 2.0)
        XCTAssertFalse(cancelled.isMutable, "a cancelled dose is finished")
        XCTAssertEqual(cancelled.syncIdentifier, identity.hexadecimalString, "the identity survives cancellation")

        let finalized = delegate.events(mutableBolus: false)
        XCTAssertEqual(finalized.count, 1)
        XCTAssertEqual(finalized.first?.raw, identity)
        XCTAssertEqual(finalized.first?.dose?.deliveredUnits, 1.25)
        XCTAssertNil(inFlight(rig.manager), "and nothing is left in flight")
    }

    // MARK: - 4. The pump's own history closes an interrupted dose

    func testAnInterruptedDoseIsFinalizedFromHistoryOnReconnect() async {
        let engine = InFlightBolusEngine()
        let (rig, delegate) = await rig(engine: engine)

        _ = await rig.manager.bolus(units: 2.0)
        guard let identity = delegate.events(mutableBolus: true).last?.raw else {
            return XCTFail("the dose must be registered before the link is lost")
        }
        XCTAssertTrue(rig.manager.status.deliveryIsUncertain)

        // The link comes back and the pump says what it did: 1.5 U of the 2 U.
        let start = inFlight(rig.manager)?["startDate"] as? Date
        engine.history = [bolusEntry(sequence: 7, at: start ?? Date(), requested: 2000, delivered: 1500)]
        await sync(rig)

        guard let recorded = delegate.syncs.last else { return XCTFail("no sync") }
        let boluses = recorded.events.filter { $0.dose?.type == .bolus }
        XCTAssertEqual(boluses.count, 1, "one dose, not one of ours and one of the pump's")
        XCTAssertEqual(boluses.first?.raw, identity, "closed under the identity it was opened with")
        XCTAssertEqual(boluses.first?.dose?.isMutable, false)
        XCTAssertEqual(boluses.first?.dose?.deliveredUnits, 1.5)
        XCTAssertNil(inFlight(rig.manager))
        XCTAssertEqual(rig.manager.rawState["lastHistorySequence"] as? NSNumber, NSNumber(value: 7))

        // Nothing was sent again: history told us what happened, it did not
        // license a retry.
        XCTAssertEqual(engine.submitted.filter { $0 == .bolus }.count, 1, "a dose is never re-delivered")

        // The dose is accounted for, so the date may advance again.
        XCTAssertNotNil(recorded.lastReconciliation)
    }

    // MARK: - 5. A dose nobody commanded was programmed on the pump

    func testAHistoryBolusThatMatchesNothingWeSentIsMarkedAsProgrammedOnThePump() async {
        let engine = InFlightBolusEngine()
        engine.finishesImmediately = true
        let (rig, delegate) = await rig(engine: engine)

        // A first sync, so the adapter has a record to compare against.
        await sync(rig)

        _ = await rig.manager.bolus(units: 2.0)
        guard let ours = delegate.events(mutableBolus: false).last?.raw else {
            return XCTFail("the commanded dose must be reported under its own identity")
        }

        // The pump's history: our 2 U, a 0.5 U the user gave on the pump a
        // minute later, and a 0.3 U from before the adapter kept any record.
        let now = Date()
        engine.history = [
            bolusEntry(sequence: 11, at: now, requested: 2000, delivered: 2000),
            bolusEntry(sequence: 12, at: now.addingTimeInterval(60), requested: 500, delivered: 500),
            bolusEntry(sequence: 13, at: now.addingTimeInterval(-3600), requested: 300, delivered: 300)
        ]
        await sync(rig)

        guard let recorded = delegate.syncs.last else { return XCTFail("no sync") }
        let boluses = recorded.events.filter { $0.dose?.type == .bolus }
        XCTAssertEqual(boluses.count, 2, "the pump's record of our own dose is not a second dose")
        XCTAssertFalse(boluses.contains { $0.raw == ours }, "and ours was already reported, under its own identity")

        let userDose = boluses.first { $0.dose?.programmedUnits == 0.5 }
        XCTAssertEqual(userDose?.dose?.wasProgrammedByPumpUI, true, "it matches nothing we sent")
        XCTAssertEqual(userDose?.dose?.deliveredUnits, 0.5, "and it still counts towards IOB")

        let older = boluses.first { $0.dose?.programmedUnits == 0.3 }
        XCTAssertNotNil(older, "a record from before the adapter kept one is still reported")
        XCTAssertEqual(
            older?.dose?.wasProgrammedByPumpUI,
            false,
            "there was nothing to compare it against, so no claim is made"
        )
    }
}

extension RecordingDelegate {
    nonisolated func events(mutableBolus mutable: Bool) -> [NewPumpEvent] {
        syncs.flatMap(\.events).filter { $0.dose?.type == .bolus && $0.dose?.isMutable == mutable }
    }
}

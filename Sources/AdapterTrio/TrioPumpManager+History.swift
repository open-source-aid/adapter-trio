import Foundation
import HealthKit
@preconcurrency import LoopKit

extension TrioPumpManager {

    struct FinalizedDose {
        let identifier: String
        let deliveredMilliunits: UInt32
        let endDate: Date
        let event: NewPumpEvent
    }

    static let firstSyncRecords: UInt16 = 100

    /// How far back `scanPumpLog()` reads.
    static let logScanRecords: UInt16 = 2000

    /// How far ahead of now a record may be dated before the pump's clock is
    /// treated as wrong.
    static let futureRecordSlack: TimeInterval = 60

    struct HistorySync {
        var events: [NewPumpEvent] = []
        var highestSequence: UInt32?
        /// The pump's own high-watermark, so the caller knows whether this
        /// page caught up or another is owed.
        var newest: UInt32?
        var finalizedInFlight: FinalizedDose?
    }

    /// Read history after the last record Trio accepted, and reconcile it
    /// against the doses this adapter commanded.
    func readHistory(session: PumpHostSession, limit: UInt16?) async -> HistorySync {
        let snapshot = currentSnapshot()
        let run = await session.submit(.readHistory(
            after: snapshot.state.lastHistorySequence,
            limit: limit
        ))
        applyOutcome(events: run.events)
        guard case let .completed(.history(entries, newest)) = run.result else { return HistorySync() }
        guard !entries.isEmpty else { return HistorySync(newest: newest) }
        guard let serial = currentSnapshot().state.pumpSerial else { return HistorySync(newest: newest) }

        let cursor = snapshot.state.lastHistorySequence
        let walked = entries.filter { $0.sequence > cursor }
        let unfinished = walked.filter(\.isStillRunning).map(\.sequence).min()
        let passable = walked.map(\.sequence).filter { sequence in
            guard let unfinished else { return true }
            return sequence < unfinished
        }

        var sync = HistorySync(
            events: [],
            highestSequence: passable.max(),
            newest: newest
        )
        var unmatched = snapshot.state.commandedDoses

        for entry in entries {
            if let index = bestMatch(for: entry, in: unmatched) {
                if let finalized = finalize(entry: entry, as: unmatched.remove(at: index)) {
                    sync.finalizedInFlight = finalized
                }
                continue
            }
            logUnmatchedBolus(entry, against: unmatched)
            guard let event = HistoryMapping.newPumpEvent(
                from: entry,
                serial: serial,
                profile: snapshot.state.basalProfile,
                timeZone: snapshot.state.timeZone,
                insulinType: snapshot.state.insulinType,
                wasProgrammedByPumpUI: programmedOnThePump(entry, recordStart: snapshot.state.doseRecordStart)
            ) else { continue }
            noteClockAndTotals(entry, event: event)
            if let reason = Self.emulationInternal(event) {
                // The absolute temp basal this adapter commands is delivered
                // by the driver as a zero rate plus an extended bolus.
                Self.hostLog(
                    "history: \(reason) at \(event.date), \(Self.emulationAmounts(entry)), "
                        + "kept out of Trio's record"
                )
                continue
            }
            sync.events.append(event)
        }
        return sync
    }

    /// The dose this record closes, or nil when it is already accounted for
    /// under its own identity, or still running.
    private func finalize(entry: HistoryEntry, as dose: TrioPumpManagerState.CommandedDose) -> FinalizedDose? {
        guard dose.isInFlight,
              case let .bolus(_, _, deliveredMilliunits, seconds, _, inProgress, _) = entry.event,
              !inProgress
        else { return nil }
        let endDate = HistoryMapping.date(ofEntry: entry).addingTimeInterval(TimeInterval(seconds))
        return FinalizedDose(
            identifier: dose.identifier,
            deliveredMilliunits: deliveredMilliunits,
            endDate: endDate,
            event: finalEvent(for: dose, deliveredMilliunits: deliveredMilliunits, endDate: endDate)
        )
    }

    /// A bolus the adapter commanded but could not recognise here is reported
    /// twice: once as the dose in flight, once as the pump's own record.
    private func logUnmatchedBolus(_ entry: HistoryEntry, against unmatched: [TrioPumpManagerState.CommandedDose]) {
        guard case let .bolus(_, requestedMilliunits, deliveredMilliunits, _, _, inProgress, emulated) = entry.event,
              !emulated
        else { return }
        let at = HistoryMapping.date(ofEntry: entry)
        let nearest = unmatched.map { abs(at.timeIntervalSince($0.startDate)) }.min()
        Self.hostLog(
            "unmatched bolus: requested \(requestedMilliunits) mU, delivered \(deliveredMilliunits) mU, "
                + "inProgress \(inProgress), nearest commanded dose "
                + (nearest.map { String(format: "%.0f s away", $0) } ?? "none")
                + ", commanded \(unmatched.map(\.requestedMilliunits))"
        )
    }

    private func noteClockAndTotals(_ entry: HistoryEntry, event: NewPumpEvent) {
        // A record dated after now cannot have happened.
        if event.date > Date().addingTimeInterval(Self.futureRecordSlack) {
            Self.hostLog(
                "history: a record dated \(event.date) is in the future — "
                    + "the pump's clock is wrong, forcing a clock sync"
            )
            store { $0.lastClockSync = nil }
        }
        // The pump's own tally for a day is the only figure that settles what
        // actually came out of it.
        if case let .dailyTotal(day, milliunits) = entry.event {
            Self.hostLog(
                "pump daily total: \(TrioInsulin.decimalUnits(milliunits: milliunits)) U "
                    + "for pump-day \(day), recorded \(event.date)"
            )
        }
    }

    /// The commanded dose a history record is, if it is one of them: the same
    /// amount, at about the same moment, and the closest such dose in time.
    private func bestMatch(
        for entry: HistoryEntry,
        in doses: [TrioPumpManagerState.CommandedDose]
    ) -> Int? {
        // An extended record is a temp basal this adapter delivered as one,
        // never a bolus it commanded, so it must not close one.
        guard case let .bolus(_, requestedMilliunits, deliveredMilliunits, _, _, _, emulated) = entry.event,
              !emulated
        else { return nil }
        let at = HistoryMapping.date(ofEntry: entry)
        let candidates = doses.enumerated().filter { _, dose in
            guard abs(at.timeIntervalSince(dose.startDate)) <= Self.doseMatchWindow else { return false }
            // The amount the pump recorded as asked for is the one to
            // compare: what it delivered may be less, because a dose can be
            // stopped.
            guard dose.isInFlight else {
                return requestedMilliunits == dose.deliveredMilliunits
                    || deliveredMilliunits == dose.deliveredMilliunits
            }
            if requestedMilliunits == dose.requestedMilliunits { return true }
            // A bolus that was stopped is recorded by the pump at what went
            // in, not at what was asked for: a 5 U dose cancelled at 1.11 U
            // comes back as a request for 1.11 U.
            return requestedMilliunits <= dose.requestedMilliunits
                && deliveredMilliunits <= dose.requestedMilliunits
                && abs(at.timeIntervalSince(dose.startDate)) <= Self.stoppedDoseWindow
        }
        return candidates.min {
            abs(at.timeIntervalSince($0.element.startDate)) < abs(at.timeIntervalSince($1.element.startDate))
        }?.offset
    }

    static func emulationAmounts(_ entry: HistoryEntry) -> String {
        switch entry.event {
        case let .bolus(_, requestedMilliunits, deliveredMilliunits, seconds, _, inProgress, _):
            return "requested \(requestedMilliunits) mU, delivered \(deliveredMilliunits) mU "
                + "over \(seconds) s, running \(inProgress)"
        case let .extendedBolusEnded(deliveredMilliunits):
            return "ended having delivered \(deliveredMilliunits) mU"
        case let .tempBasal(rate, seconds, phase):
            return "rate \(rate), \(seconds) s, \(phase)"
        default:
            return "\(entry.event)"
        }
    }

    /// Why a mapped event is the temp-basal emulation's own plumbing rather
    /// than something that happened to the person, or nil when it is not.
    static func emulationInternal(_ event: NewPumpEvent) -> String? {
        guard event.type == .tempBasal else { return nil }
        // `HistoryMapping` already gave the emulation's extended-bolus legs
        // no dose, and only those: an extended bolus the user placed on the
        // pump comes through as the bolus it is.
        guard let dose = event.dose else { return "an extended-bolus leg of an emulated temp basal" }
        guard dose.unitsPerHour == 0 else { return nil }
        return "the zero-rate pause an emulated temp basal runs on"
    }

    private func programmedOnThePump(_ entry: HistoryEntry, recordStart: Date?) -> Bool {
        switch entry.event {
        case .bolus,
             .extendedBolusEnded:
            guard let recordStart else { return false }
            return HistoryMapping.date(ofEntry: entry) >= recordStart
        default:
            return false
        }
    }

    func reconciliationDate(at syncDate: Date, unaccounted dose: TrioPumpManagerState.CommandedDose?) -> Date {
        guard let dose else { return syncDate }
        return min(syncDate, dose.startDate)
    }

    func deliver(
        events: [NewPumpEvent],
        lastReconciliation: Date?,
        replacePendingEvents: Bool
    ) async -> String? {
        let payload = UncheckedSendable(events)
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let box = ContinuationBox(continuation)
            complete { [weak self] in
                guard let self, let delegate = self.delegate else {
                    // No delegate means nothing stored them, so the cursor
                    // must not advance.
                    box.resume("no delegate to store pump events")
                    return
                }
                delegate.pumpManager(
                    self,
                    hasNewPumpEvents: payload.value,
                    lastReconciliation: lastReconciliation,
                    replacePendingEvents: replacePendingEvents
                ) { error in box.resume(error.map { "\($0)" }) }
            }
        }
    }
}

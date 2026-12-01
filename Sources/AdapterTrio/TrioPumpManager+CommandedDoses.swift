import Foundation
import HealthKit
@preconcurrency import LoopKit

// The doses this adapter commanded, and how pump history is matched
// against them.
extension TrioPumpManager {

    /// How far a pump's own record of a dose may sit from the moment this
    /// adapter submitted it and still be that dose.
    static let doseMatchWindow: TimeInterval = 10 * 60

    static let doseRecordRetention: TimeInterval = 24 * 60 * 60

    /// How far a record may sit from a commanded dose's start and still be
    /// read as that dose cut short rather than as a separate one.
    static let stoppedDoseWindow: TimeInterval = 30

    static let clockSyncInterval: TimeInterval = 60 * 60

    func tempBasalEvent(for temp: TrioPumpManagerState.CommandedTempBasal) -> NewPumpEvent? {
        let insulinType = lock.withLock { state.insulinType }
        let dose = DoseEntry(
            type: .tempBasal,
            startDate: temp.startDate,
            endDate: temp.startDate.addingTimeInterval(TimeInterval(temp.seconds)),
            value: TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour: temp.milliunitsPerHour),
            unit: .unitsPerHour,
            decisionId: nil,
            syncIdentifier: temp.identifier,
            insulinType: insulinType,
            automatic: true,
            isMutable: true
        )
        return NewPumpEvent(
            date: temp.startDate, dose: dose, raw: Data(temp.identifier.utf8),
            title: "Temp basal", type: .tempBasal
        )
    }

    func pendingEvent(for dose: TrioPumpManagerState.CommandedDose) -> NewPumpEvent {
        let insulinType = lock.withLock { state.insulinType }
        let requested = TrioInsulin.loopKitUnits(milliunits: dose.requestedMilliunits)
        let entry = DoseEntry(
            type: .bolus,
            startDate: dose.startDate,
            endDate: dose.startDate.addingTimeInterval(estimatedDuration(toBolus: requested)),
            value: requested,
            unit: .units,
            decisionId: nil,
            deliveredUnits: TrioInsulin.loopKitUnits(milliunits: dose.deliveredMilliunits),
            insulinType: insulinType,
            automatic: dose.automatic,
            isMutable: true
        )
        return NewPumpEvent(date: dose.startDate, dose: entry, raw: dose.raw, title: "Bolus", type: .bolus)
    }

    func finalEvent(
        for dose: TrioPumpManagerState.CommandedDose,
        deliveredMilliunits: UInt32,
        endDate: Date
    ) -> NewPumpEvent {
        let insulinType = lock.withLock { state.insulinType }
        let entry = DoseEntry(
            type: .bolus,
            startDate: dose.startDate,
            endDate: max(endDate, dose.startDate),
            value: TrioInsulin.loopKitUnits(milliunits: dose.requestedMilliunits),
            unit: .units,
            decisionId: nil,
            deliveredUnits: TrioInsulin.loopKitUnits(milliunits: deliveredMilliunits),
            insulinType: insulinType,
            automatic: dose.automatic,
            isMutable: false
        )
        return NewPumpEvent(date: dose.startDate, dose: entry, raw: dose.raw, title: "Bolus", type: .bolus)
    }

    /// Register the dose before anything is sent, so a link lost a moment
    /// later leaves a dose Loop knows about rather than nothing at all.
    func register(commanded dose: TrioPumpManagerState.CommandedDose) async {
        store {
            $0.commandedDoses.append(dose)
            if $0.doseRecordStart == nil { $0.doseRecordStart = dose.startDate }
        }
        // Appended, not a replacement: this adds a mutable dose rather than
        // claiming to know the whole of pending delivery.
        _ = await deliver(events: [pendingEvent(for: dose)], lastReconciliation: nil, replacePendingEvents: false)
    }

    /// Whether `dose` may still be delivering.
    func isInFlight(_ dose: TrioPumpManagerState.CommandedDose) -> Bool {
        lock.withLock { state.commandedDoses.first { $0.identifier == dose.identifier }?.isInFlight ?? false }
    }

    /// Note what the pump has delivered so far, without changing identity.
    func noteInFlight(deliveredMilliunits: UInt32) {
        lock.withLock {
            // The most recent, not the first: a dose whose outcome was
            // uncertain stays in flight until pump history accounts for it,
            // and keying on the first would write every later dose's progress
            // onto that stale one and close it with another dose's amount.
            guard let index = state.commandedDoses.lastIndex(where: { $0.isInFlight }),
                  deliveredMilliunits > state.commandedDoses[index].deliveredMilliunits
            else { return }
            state.commandedDoses[index].deliveredMilliunits = deliveredMilliunits
        }
    }

    /// Close the dose in flight under its own identity, once, and tell Loop.
    @discardableResult
    func finalizeInFlightDose(deliveredMilliunits: UInt32, endDate: Date) async -> DoseEntry? {
        let dose: TrioPumpManagerState.CommandedDose? = lock.withLock {
            guard let index = state.commandedDoses.lastIndex(where: { $0.isInFlight }) else { return nil }
            state.commandedDoses[index].deliveredMilliunits = deliveredMilliunits
            state.commandedDoses[index].finishedDate = endDate
            return state.commandedDoses[index]
        }
        guard let dose else { return nil }
        complete { [weak self] in
            guard let self else { return }
            self.delegate?.pumpManagerDidUpdateState(self)
        }
        let event = finalEvent(for: dose, deliveredMilliunits: deliveredMilliunits, endDate: endDate)
        _ = await deliver(events: [event], lastReconciliation: nil, replacePendingEvents: false)
        return event.dose
    }

    /// Close the dose in flight from the outcome of the command that was
    /// delivering it.
    func settleInFlightDose(_ dose: TrioPumpManagerState.CommandedDose, result: CommandResult) async {
        guard isInFlight(dose) else { return }
        let delivered: UInt32
        var endDate = Date()
        switch result {
        case let .completed(report):
            if case let .delivered(milliunits) = report {
                // Zero from a command that ran to completion is not a
                // measurement, it is the absence of one — a pump whose bolus
                // status has already cleared reads as zero.
                guard milliunits > 0 else {
                    Self.hostLog("bolus completed reporting nothing delivered; leaving it to pump history")
                    return
                }
                delivered = milliunits
            } else {
                delivered = dose.requestedMilliunits
            }
        case let .approximated(approximation):
            guard case let .bolus(_, deliveredMilliunits, seconds) = approximation else {
                delivered = dose.requestedMilliunits
                break
            }
            guard deliveredMilliunits > 0 else {
                // Same reasoning.
                Self.hostLog("bolus approximated at nothing delivered; leaving it to pump history")
                return
            }
            delivered = deliveredMilliunits
            endDate = dose.startDate.addingTimeInterval(TimeInterval(seconds))
        case .failed,
             .notSubmitted,
             .refused:
            // Nothing reached the pump, or it is known not to have taken
            // effect.
            await finalizeInFlightDose(deliveredMilliunits: 0, endDate: endDate)
            store { $0.commandedDoses.removeAll { $0.identifier == dose.identifier } }
            return
        case .uncertain:
            return
        }
        await finalizeInFlightDose(deliveredMilliunits: delivered, endDate: endDate)
    }

    /// The delivered amount reported by the command that was delivering,
    /// taken from its own `Event.finished` rather than from the stop's.
    static func deliveredMilliunits(inFinishedEvents events: [Event], excluding stopId: UInt32?) -> UInt32? {
        for event in events.reversed() {
            guard case let .finished(id, outcome) = event, id != stopId else { continue }
            switch outcome {
            case let .completed(report):
                if case let .delivered(milliunits) = report { return milliunits }
            case let .approximated(approximation):
                if case let .bolus(_, deliveredMilliunits, _) = approximation { return deliveredMilliunits }
            default:
                continue
            }
        }
        return nil
    }
}

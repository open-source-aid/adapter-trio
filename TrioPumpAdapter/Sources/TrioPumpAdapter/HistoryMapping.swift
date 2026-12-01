import Foundation
import HealthKit
@preconcurrency import LoopKit
import PumpHostKit

/// Turning the engine's history into the events Trio stores.
///
/// Identity is the point of this file. `HistoryEntry.sequence` is the device's
/// own record number, and `historySyncId(serial:sequence:)` is the ABI's
/// combination of it with the pump serial — the same string every platform
/// computes, so a record read twice, or read by two apps, is one record.
///
/// One wrinkle in LoopKit worth knowing about: `NewPumpEvent.init` *overwrites*
/// `dose.syncIdentifier` with `raw.hexadecimalString`, whatever the dose was
/// built with. The sync id therefore has to travel in `raw`, which is exactly
/// what the Loop mapping table says (`raw` = `sync_id` bytes). The dose's
/// identifier is then the hex of those bytes: a different spelling of the same
/// identity, one-to-one with it, stable across syncs.
public enum HistoryMapping {
    /// The identity Trio deduplicates on.
    public static func syncIdentifier(serial: String, sequence: UInt32) -> String {
        historySyncId(serial: serial, sequence: sequence)
    }

    /// The bytes that identity travels in.
    public static func rawIdentity(serial: String, sequence: UInt32) -> Data {
        Data(syncIdentifier(serial: serial, sequence: sequence).utf8)
    }

    public static func date(ofEntry entry: HistoryEntry) -> Date {
        Date(timeIntervalSince1970: Double(entry.unixMillis) / 1000)
    }

    /// Every entry the engine reported, as LoopKit pump events.
    ///
    /// `profile` and `timeZone` are only consulted for a percent temp basal:
    /// Trio stores absolute rates, so a percentage has to be resolved against
    /// the profile that was active when the temp basal started. An entry whose
    /// percentage cannot be resolved is still reported — with no dose, so it
    /// is never counted as insulin that was not measured.
    public static func newPumpEvents(
        from entries: [HistoryEntry],
        serial: String,
        profile: [BasalSegment],
        timeZone: TimeZone,
        insulinType: InsulinType?
    ) -> [NewPumpEvent] {
        entries.compactMap {
            newPumpEvent(from: $0, serial: serial, profile: profile, timeZone: timeZone, insulinType: insulinType)
        }
    }

    /// - Parameter wasProgrammedByPumpUI: whether this record is a dose
    ///   somebody started on the pump itself. The pump does not say, and
    ///   nothing here guesses: the caller decides it by reconciling the
    ///   record against what it commanded, and passes false — "no claim" —
    ///   whenever it cannot. It is carried on bolus doses only, because a
    ///   bolus is the only dose that can be told apart that way.
    public static func newPumpEvent(
        from entry: HistoryEntry,
        serial: String,
        profile: [BasalSegment],
        timeZone: TimeZone,
        insulinType: InsulinType?,
        wasProgrammedByPumpUI: Bool = false
    ) -> NewPumpEvent? {
        let at = date(ofEntry: entry)
        let raw = rawIdentity(serial: serial, sequence: entry.sequence)
        let syncIdentifier = self.syncIdentifier(serial: serial, sequence: entry.sequence)

        switch entry.event {
        case let .bolus(kind, requestedMilliunits, deliveredMilliunits, seconds, automatic, inProgress, emulated):
            // Priming fills the tubing and the cannula. It leaves the
            // cartridge but never the person, so it is recorded as the event
            // it is and carries no dose — counting it as a bolus would put
            // insulin into IOB that nobody received.
            if kind == .priming {
                return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Prime", type: .prime)
            }
            // An absolute temp basal is delivered as an extended bolus, and
            // the records that leaves are fragments: a window cut short by
            // the next enactment, stamped with what elapsed rather than the
            // rate that was asked for. The adapter reports the temp basal it
            // commanded instead; this stays in history as an event so the
            // record is complete, and carries no dose so the same insulin is
            // never counted twice.
            //
            // Only the driver's own. An extended bolus the user placed on the
            // pump is a dose like any other and falls through to be reported
            // as one; the driver says which is which rather than this guessing.
            if emulated {
                return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Temp basal", type: .tempBasal)
            }
            let dose = DoseEntry(
                type: .bolus,
                startDate: at,
                endDate: at.addingTimeInterval(TimeInterval(seconds)),
                value: TrioInsulin.loopKitUnits(milliunits: requestedMilliunits),
                unit: .units,
                decisionId: nil,
                deliveredUnits: TrioInsulin.loopKitUnits(milliunits: deliveredMilliunits),
                syncIdentifier: syncIdentifier,
                insulinType: insulinType,
                automatic: automatic,
                // `Bolus { in_progress: true }` maps straight onto
                // `DoseEntry.isMutable`: the amount can still change.
                isMutable: inProgress,
                wasProgrammedByPumpUI: wasProgrammedByPumpUI
            )
            return NewPumpEvent(date: at, dose: dose, raw: raw, title: title(forBolus: kind), type: .bolus)

        case let .extendedBolusEnded(deliveredMilliunits):
            // Extended boluses are not exposed to LoopKit (it has no concept
            // of one), but the insulin was delivered and has to be recorded.
            let dose = DoseEntry(
                type: .bolus,
                startDate: at,
                endDate: at,
                value: TrioInsulin.loopKitUnits(milliunits: deliveredMilliunits),
                unit: .units,
                decisionId: nil,
                deliveredUnits: TrioInsulin.loopKitUnits(milliunits: deliveredMilliunits),
                syncIdentifier: syncIdentifier,
                insulinType: insulinType,
                automatic: false,
                wasProgrammedByPumpUI: wasProgrammedByPumpUI
            )
            return NewPumpEvent(date: at, dose: dose, raw: raw, title: "Extended bolus", type: .bolus)

        case let .tempBasal(rate, seconds, phase):
            guard let milliunitsPerHour = TempBasalResolution.absoluteMilliunitsPerHour(
                rate, profile: profile, at: at, timeZone: timeZone
            ) else {
                // A percentage with no profile to resolve it against. Recorded
                // as an event so the history is complete, without a dose so
                // nothing downstream invents a rate.
                return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Temp basal", type: .tempBasal)
            }
            let dose = DoseEntry(
                type: .tempBasal,
                startDate: at,
                endDate: at.addingTimeInterval(TimeInterval(seconds)),
                value: TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour: milliunitsPerHour),
                unit: .unitsPerHour,
                decisionId: nil,
                syncIdentifier: syncIdentifier,
                scheduledBasalRate: scheduledQuantity(profile: profile, at: at, timeZone: timeZone),
                insulinType: insulinType,
                automatic: true,
                isMutable: phase != .ended
            )
            return NewPumpEvent(date: at, dose: dose, raw: raw, title: "Temp basal", type: .tempBasal)

        case .suspended:
            return NewPumpEvent(
                date: at,
                dose: DoseEntry(suspendDate: at),
                raw: raw,
                title: "Suspend",
                type: .suspend
            )

        case .resumed:
            return NewPumpEvent(
                date: at,
                dose: DoseEntry(resumeDate: at, insulinType: insulinType),
                raw: raw,
                title: "Resume",
                type: .resume
            )

        case .rewound:
            return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Rewind", type: .rewind)

        case let .replaced(component):
            guard let replaceable = replaceableComponent(component) else {
                return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Replaced \(component)")
            }
            return NewPumpEvent(
                date: at,
                dose: nil,
                raw: raw,
                title: "Replaced \(replaceable.rawValue)",
                type: .replaceComponent(componentType: replaceable)
            )

        case let .alarm(alarm):
            return NewPumpEvent(
                date: at,
                dose: nil,
                raw: raw,
                title: title(forAlarm: alarm),
                type: .alarm,
                alarmType: alarmType(alarm)
            )

        case let .alarmCleared(alarm):
            return NewPumpEvent(
                date: at,
                dose: nil,
                raw: raw,
                title: String(
                    format: String(localized: "%@ cleared", comment: "A pump alarm that has ended"),
                    title(forAlarm: alarm)
                ),
                type: .alarmClear,
                alarmType: alarmType(alarm)
            )

        case .basalProfileChanged:
            return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Basal profile changed")

        case let .clockChanged(previousLocalSeconds):
            return NewPumpEvent(
                date: at,
                dose: nil,
                raw: raw,
                title: "Clock changed from \(previousLocalSeconds)"
            )

        case let .dailyTotal(_, milliunits):
            return NewPumpEvent(
                date: at,
                dose: nil,
                raw: raw,
                title: "Daily total \(TrioInsulin.decimalUnits(milliunits: milliunits)) U"
            )

        case let .limitChanged(change):
            return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Limit changed: \(change)")

        case let .unrecognized(detail):
            // Not dropped. An unmapped record still has an identity, and
            // dropping it would make the next sync read it again forever.
            return NewPumpEvent(date: at, dose: nil, raw: raw, title: "Pump event (\(detail))")
        }
    }

    /// What the alarm was, in the history row's own title.
    ///
    /// Trio renders a pump event's title and nothing else, so an alarm whose
    /// title is the word "Alarm" tells the reader only that something rang.
    /// `PumpAlarmType` carries the detail but nothing displays it.
    public static func title(forAlarm alarm: Alarm) -> String {
        switch alarm.kind {
        case .occlusion: return String(localized: "Occlusion", comment: "Pump alarm")
        case .reservoirLow: return String(localized: "Reservoir low", comment: "Pump alarm")
        case .reservoirEmpty: return String(localized: "Reservoir empty", comment: "Pump alarm")
        case .batteryLow: return String(localized: "Battery low", comment: "Pump alarm")
        case .batteryEmpty: return String(localized: "Battery empty", comment: "Pump alarm")
        case .autoOff: return String(localized: "Auto-off", comment: "Pump alarm")
        case .noDelivery: return String(localized: "Delivery stopped", comment: "Pump alarm")
        case .other,
             .unrecognized:
            // The pump's own number, because a code is what a support thread
            // can actually look up.
            return String(
                format: String(localized: "Pump alarm %@", comment: "Pump alarm with its device code"),
                String(alarm.code)
            )
        }
    }

    /// `AlarmKind` to LoopKit's `PumpAlarmType`, as the Loop mapping table
    /// spells it out. `other` carries the device's own code so a support
    /// thread has something to go on.
    public static func alarmType(_ alarm: Alarm) -> PumpAlarmType {
        switch alarm.kind {
        case .occlusion: return .occlusion
        case .reservoirLow: return .lowInsulin
        case .reservoirEmpty: return .noInsulin
        case .batteryLow: return .lowPower
        case .batteryEmpty: return .noPower
        case .autoOff: return .autoOff
        case .noDelivery: return .noDelivery
        case .other,
             .unrecognized: return .other("\(alarm.code)")
        }
    }

    private static func replaceableComponent(_ component: Component) -> ReplaceableComponent? {
        switch component {
        case .reservoir: return .reservoir
        case .cannula,
             .tubing: return .infusionSet
        case .pump: return .pump
        case .battery,
             .unrecognized: return nil
        }
    }

    private static func scheduledQuantity(
        profile: [BasalSegment],
        at date: Date,
        timeZone: TimeZone
    ) -> LoopQuantity? {
        guard let scheduled = TempBasalResolution.scheduledMilliunitsPerHour(
            profile: profile, at: date, timeZone: timeZone
        ) else { return nil }
        return LoopQuantity(
            unit: .internationalUnitsPerHour,
            doubleValue: TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour: scheduled)
        )
    }

    private static func title(forBolus kind: BolusKind) -> String {
        switch kind {
        case .normal: return "Bolus"
        case .smb: return "Automatic bolus"
        case .priming: return "Prime"
        case .extended: return "Extended bolus"
        case .combined: return "Combined bolus"
        case .unrecognized: return "Bolus"
        }
    }
}

extension HKUnit {
    static let internationalUnitsPerHour = HKUnit.internationalUnit().unitDivided(by: .hour())
}

public extension HistoryEntry {
    /// Whether the pump will still rewrite this record.
    ///
    /// A delivery in progress is logged at its start and rewritten in place
    /// when it ends, keeping its sequence. Until that happens the record is
    /// not final, and a history cursor that passes it loses the finished
    /// version for good.
    var isStillRunning: Bool {
        switch event {
        case let .bolus(_, _, _, _, _, inProgress, _): return inProgress
        case let .tempBasal(_, _, phase): return phase != .ended
        default: return false
        }
    }
}

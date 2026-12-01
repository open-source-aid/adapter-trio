import Foundation
import AdapterTrio

// Turning the host's model into rows. One place, so that two screens cannot
// round the same reservoir differently.

enum YpsoFormat {
    /// Milliunits as units, to one decimal: the grid the pump itself uses.
    static func units(milliunits: UInt32) -> String {
        let value = Decimal(milliunits) / 1000
        return "\(unitFormatter.string(from: value as NSDecimalNumber) ?? "—") U"
    }

    static func percent(_ value: UInt16) -> String { "\(value)%" }

    static func serial(_ serial: UInt32) -> String { String(serial) }

    static func time(_ date: Date) -> String { timeFormatter.string(from: date) }

    private static let unitFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 1
        formatter.maximumFractionDigits = 2
        formatter.minimumIntegerDigits = 1
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    /// A placeholder for a value the pump has not reported. Not "0", which
    /// would be a reading.
    static var noValue: String {
        String(localized: "Not reported", bundle: .module, comment: "A value the pump has not sent")
    }
}

extension EngineState {
    /// What the engine's state means, in a sentence a user can act on.
    var ypsoDescription: String {
        switch self {
        case .loading:
            return String(localized: "Starting up", bundle: .module, comment: "Engine state: loading")
        case .unpaired:
            return String(localized: "Not paired", bundle: .module, comment: "Engine state: unpaired")
        case .pairing:
            return String(localized: "Pairing", bundle: .module, comment: "Engine state: pairing")
        case .paired:
            return String(localized: "Paired", bundle: .module, comment: "Engine state: paired")
        case .keyRejected:
            return String(
                localized: "Key rejected by the pump",
                bundle: .module,
                comment: "Engine state: the pump refused the stored key"
            )
        case .unrecognized:
            return String(
                localized: "Reported a state this app does not know",
                bundle: .module,
                comment: "Engine state: unrecognized"
            )
        }
    }
}

extension PumpMode {
    var ypsoDescription: String {
        switch self {
        case .unknown:
            return String(localized: "Unknown", bundle: .module, comment: "Pump mode: unknown")
        case .off:
            return String(localized: "Off", bundle: .module, comment: "Pump mode: off")
        case .suspended:
            return String(localized: "Suspended", bundle: .module, comment: "Pump mode: suspended")
        case .running:
            return String(localized: "Delivering", bundle: .module, comment: "Pump mode: running")
        case .unrecognized:
            return String(localized: "Unrecognised", bundle: .module, comment: "Pump mode: unrecognized")
        }
    }
}

extension Basal {
    var ypsoDescription: String {
        switch self {
        case .unknown:
            return String(localized: "Unknown", bundle: .module, comment: "Basal: unknown")
        case .scheduled:
            return String(localized: "Scheduled", bundle: .module, comment: "Basal: following the profile")
        case let .temporary(rate, seconds):
            let amount: String
            switch rate {
            case let .percent(percent):
                amount = YpsoFormat.percent(percent)
            case let .absolute(milliunitsPerHour):
                amount = "\(YpsoFormat.units(milliunits: milliunitsPerHour))/h"
            }
            return String(
                format: String(
                    localized: "Temporary, %1$@ for %2$@",
                    bundle: .module,
                    comment: "Basal: a temp basal, its rate and its duration"
                ),
                amount,
                YpsoFormat.duration(seconds: seconds)
            )
        case .unrecognized:
            return String(localized: "Unrecognised", bundle: .module, comment: "Basal: unrecognized")
        }
    }
}

extension Bolus {
    var ypsoDescription: String {
        switch self {
        case .unknown:
            return String(localized: "Unknown", bundle: .module, comment: "Bolus: unknown")
        case .idle:
            return String(localized: "None running", bundle: .module, comment: "Bolus: idle")
        case let .immediate(requested, delivered):
            return String(
                format: String(
                    localized: "%1$@ of %2$@ delivered",
                    bundle: .module,
                    comment: "Bolus: progress, delivered of requested"
                ),
                YpsoFormat.units(milliunits: delivered),
                YpsoFormat.units(milliunits: requested)
            )
        case .unrecognized:
            return String(localized: "Unrecognised", bundle: .module, comment: "Bolus: unrecognized")
        }
    }
}

extension Extended {
    var ypsoDescription: String {
        switch self {
        case .unknown:
            return String(localized: "Unknown", bundle: .module, comment: "Extended bolus: unknown")
        case .idle:
            return String(localized: "None running", bundle: .module, comment: "Extended bolus: idle")
        case let .running(milliunits, seconds):
            return String(
                format: String(
                    localized: "%1$@ over %2$@",
                    bundle: .module,
                    comment: "Extended bolus: amount over a duration"
                ),
                YpsoFormat.units(milliunits: milliunits),
                YpsoFormat.duration(seconds: seconds)
            )
        case .unrecognized:
            return String(localized: "Unrecognised", bundle: .module, comment: "Extended bolus: unrecognized")
        }
    }
}

extension AlarmKind {
    var ypsoDescription: String {
        switch self {
        case .occlusion:
            return String(localized: "Occlusion", bundle: .module, comment: "Alarm: occlusion")
        case .reservoirLow:
            return String(localized: "Reservoir low", bundle: .module, comment: "Alarm: reservoir low")
        case .reservoirEmpty:
            return String(localized: "Reservoir empty", bundle: .module, comment: "Alarm: reservoir empty")
        case .batteryLow:
            return String(localized: "Battery low", bundle: .module, comment: "Alarm: battery low")
        case .batteryEmpty:
            return String(localized: "Battery empty", bundle: .module, comment: "Alarm: battery empty")
        case .autoOff:
            return String(localized: "Auto-off", bundle: .module, comment: "Alarm: auto-off")
        case .noDelivery:
            return String(localized: "No delivery", bundle: .module, comment: "Alarm: no delivery")
        case .other:
            return String(localized: "Pump alarm", bundle: .module, comment: "Alarm: other")
        case .unrecognized:
            return String(localized: "Unrecognised alarm", bundle: .module, comment: "Alarm: unrecognized")
        }
    }
}

extension YpsoFormat {
    static func duration(seconds: UInt64) -> String {
        let interval = TimeInterval(seconds)
        return durationFormatter.string(from: interval) ?? "\(seconds)s"
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .short
        return formatter
    }()
}

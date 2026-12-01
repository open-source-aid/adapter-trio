import Foundation
@preconcurrency import LoopKit

// How a command ends, and what LoopKit is told about it.

public enum TrioPumpAdapterError: LocalizedError, Equatable {
    /// There is no session: the state a fresh install is in until a pairing
    /// is imported or one is made with `Command.pair` — not a fault.
    case notPaired
    case notBuilt(CommandKind)
    case unsupported(CommandKind)
    case refused(Refusal)
    case failed(Failure)
    case hostViolation(String)
    /// A percent rate with no profile to resolve it against, or a profile
    /// request before one has been read.
    case noActiveBasalProfile
    case belowSupportedMinimum
    case driverNotLinked

    /// Whether the same request may be sent again without risking a double
    /// delivery.
    public var isSafeToResubmit: Bool {
        switch self {
        case .belowSupportedMinimum,
             .driverNotLinked,
             .failed,
             .noActiveBasalProfile,
             .notBuilt,
             .notPaired,
             .refused,
             .unsupported:
            return true
        case .hostViolation:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .notPaired:
            return "Pump not paired"
        case let .notBuilt(kind):
            return "\(label(kind)) is not available in this build"
        case let .unsupported(kind):
            return "\(label(kind)) is not supported by this pump"
        case .refused:
            return "Pump refused the command"
        case .failed:
            return "Pump command failed"
        case .hostViolation:
            return "Pump communication stopped"
        case .noActiveBasalProfile:
            return "No active basal profile"
        case .belowSupportedMinimum:
            return "Amount is below what this pump can deliver"
        case .driverNotLinked:
            return "Pump driver missing"
        }
    }

    public var failureReason: String? {
        switch self {
        case .notPaired:
            return "No pairing has been imported for this pump yet."
        case .notBuilt:
            return "This build of Trio reads the pump but does not command delivery."
        case .unsupported:
            return "The pump does not offer this command."
        case let .refused(refusal):
            return "Nothing was sent to the pump (\(refusal)). It is safe to try again."
        case let .failed(failure):
            return "The command did not take effect (\(failure))."
        case let .hostViolation(detail):
            return detail
        case .noActiveBasalProfile:
            return "The pump's basal profile has not been read yet, so a percentage rate cannot be converted to a rate."
        case .belowSupportedMinimum:
            return "The pump has no supported value at or below the requested amount."
        case .driverNotLinked:
            return "This build does not include the pump driver."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .notPaired:
            return "Import a pairing for this pump, then try again."
        case .driverNotLinked,
             .notBuilt,
             .unsupported:
            return nil
        case .failed,
             .noActiveBasalProfile,
             .refused:
            return "Try again."
        case .hostViolation:
            return "Disconnect and reconnect the pump."
        case .belowSupportedMinimum:
            return "Ask for a larger amount."
        }
    }

    private func label(_ kind: CommandKind) -> String {
        switch kind {
        case .bolus,
             .rateBolus: return "Bolus"
        case .extendedBolus: return "Extended bolus"
        case .tempBasal: return "Temporary basal"
        case .setBasalProfile: return "Basal profile change"
        case .setDeliveryLimits: return "Delivery limits"
        case .suspend: return "Suspend"
        case .resume: return "Resume"
        default: return "This command"
        }
    }
}

public enum CommandResult: Equatable, Sendable {
    case completed(Report)
    case approximated(Approximation)
    case refused(Refusal)
    case uncertain
    case failed(Failure)
    case notSubmitted(TrioPumpAdapterError)

    public init(outcome: Outcome) {
        switch outcome {
        case let .completed(report): self = .completed(report)
        case let .approximated(approximation): self = .approximated(approximation)
        case let .refused(refusal): self = .refused(refusal)
        case .unknown: self = .uncertain
        case let .failed(failure): self = .failed(failure)
        case let .unrecognized(detail):
            // An outcome this build does not understand came back from a
            // command that may have been sent.
            self = .failed(.unrecognized)
            _ = detail
        }
    }

    /// True when nothing reached the pump, so the caller may change the
    /// request and submit it again.
    public var isSafeToResubmit: Bool {
        switch self {
        case .failed,
             .refused: return true
        case let .notSubmitted(error): return error.isSafeToResubmit
        case .uncertain: return false
        case .approximated,
             .completed: return true
        }
    }

    /// True only for the one case where delivery may have happened and the
    /// adapter cannot tell.
    public var isDeliveryUncertain: Bool {
        if case .uncertain = self { return true }
        return false
    }

    public var succeeded: Bool {
        switch self {
        case .approximated,
             .completed: return true
        case .failed,
             .notSubmitted,
             .refused,
             .uncertain: return false
        }
    }

    public var pumpManagerError: PumpManagerError? {
        switch self {
        case .approximated,
             .completed:
            return nil
        case .uncertain:
            // The only mapping for this case.
            return .uncertainDelivery
        case let .refused(refusal):
            return .deviceState(TrioPumpAdapterError.refused(refusal))
        case let .failed(failure):
            switch failure {
            case .disconnected:
                return .connection(TrioPumpAdapterError.failed(failure))
            case .host,
                 .protocol,
                 .unrecognized:
                return .communication(TrioPumpAdapterError.failed(failure))
            case .keyRejected,
                 .status:
                return .deviceState(TrioPumpAdapterError.failed(failure))
            }
        case let .notSubmitted(error):
            switch error {
            case .belowSupportedMinimum,
                 .driverNotLinked,
                 .noActiveBasalProfile,
                 .notBuilt,
                 .notPaired,
                 .unsupported:
                return .configuration(error)
            case .refused:
                return .deviceState(error)
            case .failed,
                 .hostViolation:
                return .communication(error)
            }
        }
    }

    /// The error a `(Error?) -> Void` completion is given.
    public var error: Error? { pumpManagerError }
}

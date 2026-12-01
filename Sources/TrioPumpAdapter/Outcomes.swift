import Foundation
@preconcurrency import LoopKit
import PumpHostKit

// How a command ends, and what LoopKit is told about it.
//
// The one rule worth stating twice, because getting it backwards is the worst
// bug in this package:
//
// * `Outcome.refused` means **nothing was sent**. It is safe to change the
//   request and submit it again.
// * `Outcome.unknown` means **something was sent and the result is not
//   known**. It becomes `PumpManagerError.uncertainDelivery` and
//   `PumpManagerStatus.deliveryIsUncertain`, and it is never retried — not by
//   this adapter, not after a reconnect, not ever automatically.

/// What this adapter could not do, in words a Trio screen can act on.
public enum TrioPumpAdapterError: LocalizedError, Equatable {
    /// There is no session: the state a fresh install is in until a pairing
    /// is imported or one is made with `Command.pair` — not a fault.
    case notPaired
    /// The driver was built without the feature this command needs. The
    /// bindings' `delivery` feature is the one that matters today.
    case notBuilt(CommandKind)
    /// The device cannot do this at all, in any build.
    case unsupported(CommandKind)
    /// The engine refused before sending anything. Safe to change and resubmit.
    case refused(Refusal)
    /// The command failed in a way known not to have taken effect.
    case failed(Failure)
    /// The host stopped the engine for breaking the driver contract.
    case hostViolation(String)
    /// A percent rate with no profile to resolve it against, or a profile
    /// request before one has been read.
    case noActiveBasalProfile
    /// Nothing the device supports is at or below what was asked for.
    case belowSupportedMinimum
    /// The driver is not linked into this build of the bindings.
    case driverNotLinked

    /// Whether the same request may be sent again without risking a double
    /// delivery. False for anything that may have reached the pump.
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

/// The end of one command, as the host reported it.
public enum CommandResult: Equatable, Sendable {
    case completed(Report)
    /// Done, but not exactly as asked. What was achieved is in the payload.
    case approximated(Approximation)
    /// Nothing was sent.
    case refused(Refusal)
    /// Something was sent and the result is not known. Never retried.
    case uncertain
    case failed(Failure)
    /// The adapter never submitted it, and says why.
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
            // command that may have been sent. The conservative reading of an
            // unreadable answer is "we do not know".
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

    /// The error LoopKit is given, or nil on success.
    public var pumpManagerError: PumpManagerError? {
        switch self {
        case .approximated,
             .completed:
            return nil
        case .uncertain:
            // The only mapping for this case. Not `.communication`, which a
            // caller is free to retry.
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

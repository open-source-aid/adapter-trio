import Foundation

#if canImport(CoreBluetooth)
import CoreBluetooth

// MARK: - Errors surfaced as results

/// What a CoreBluetooth error actually means, before it is flattened into a
/// `BleResult`.
enum BleErrorClass: Equatable {
    /// `INSUFFICIENT_AUTHENTICATION` (0x05) or `INSUFFICIENT_ENCRYPTION`
    /// (0x0F). iOS is starting pairing; the operation did not happen.
    case pairingRequired(code: UInt8)
    /// `INSUFFICIENT_AUTHORIZATION` (0x08). Deliberately *not* a pairing
    /// prompt: authorisation is an application-level credential,
    /// CoreBluetooth starts no pairing for it, and the driver treats it as
    /// "that credential was refused, try the next one" rather than as a
    /// security-level problem. Not terminal either — the engine has work to
    /// do about it.
    case authorizationRequired(code: UInt8)
    case pumpRefused(code: UInt8)
    case linkLost(bonding: BondingFailure?)
    case terminal
}

/// How a CoreBluetooth error becomes a `BleResult`.
enum BleErrorMapping {
    static func classify(_ error: Error) -> BleErrorClass {
        let nsError = error as NSError
        if nsError.domain == CBATTErrorDomain {
            let code = nsError.code
            guard code > 0, code <= 0xFF else { return .terminal }
            switch CBATTError.Code(rawValue: code) {
            case .some(.insufficientAuthentication), .some(.insufficientEncryption):
                return .pairingRequired(code: UInt8(code))
            case .some(.insufficientAuthorization):
                return .authorizationRequired(code: UInt8(code))
            default:
                return .pumpRefused(code: UInt8(code))
            }
        }
        if nsError.domain == CBErrorDomain {
            switch CBError.Code(rawValue: nsError.code) {
            case .some(.peripheralDisconnected),
                 .some(.connectionTimeout),
                 .some(.connectionFailed),
                 .some(.notConnected):
                return .linkLost(bonding: nil)
            case .some(.encryptionTimedOut):
                return .linkLost(bonding: .notCompleted)
            case .some(.peerRemovedPairingInformation):
                return .linkLost(bonding: .peerForgotBond)
            case .some(.tooManyLEPairedDevices):
                return .linkLost(bonding: .tooManyPairedDevices)
            default:
                return .terminal
            }
        }
        return .terminal
    }

    static func result(for error: Error) -> BleResult {
        result(of: classify(error))
    }

    static func result(of classification: BleErrorClass) -> BleResult {
        switch classification {
        case let .pairingRequired(code), let .authorizationRequired(code), let .pumpRefused(code):
            // The status byte goes back unchanged.
            return .status(code: code)
        case .linkLost:
            // Pairing that failed arrives as a disconnect, and that is the
            // truth of it: the link is gone.
            return .disconnected
        case .terminal:
            return .failed
        }
    }
}

/// The bonding state machine, kept apart from the radio so it can be read —
/// and tested — on its own.
struct BondingMonitor {
    enum Event: Equatable {
        case operationSucceeded
        case operationFailed(BleErrorClass)
        /// The link dropped, with whatever CoreBluetooth said about it.
        case disconnected(BleErrorClass?)
        case connecting
    }

    private(set) var state: BondingState = .unknown

    /// Applies `event`, and returns the new state only when it changed, so a
    /// caller can publish transitions without filtering duplicates.
    @discardableResult
    mutating func apply(_ event: Event) -> BondingState? {
        let next = Self.next(from: state, for: event)
        guard next != state else { return nil }
        state = next
        return next
    }

    private static func next(from state: BondingState, for event: Event) -> BondingState {
        switch event {
        case .connecting:
            // A new attempt: a prompt from the last one is gone, and a past
            // failure should not be reported as this attempt's.
            switch state {
            case .bonded: return .bonded
            case .unknown, .pairing, .failed: return .unknown
            }

        case .operationFailed(.pairingRequired):
            // Even from `.bonded`: if the peripheral is asking again, the
            // link is not encrypted now, whatever was true a moment ago.
            return .pairing

        case .operationSucceeded,
             .operationFailed(.pumpRefused),
             .operationFailed(.authorizationRequired):
            // The pump answered at the ATT layer, which it only does once the
            // security gate it just failed us on is satisfied.
            return state == .pairing ? .bonded : state

        case let .operationFailed(.linkLost(bonding)),
             let .disconnected(.some(.linkLost(bonding))):
            if let bonding { return .failed(bonding) }
            return state == .pairing ? .failed(.linkLost) : state

        case .operationFailed(.terminal), .disconnected(.some(.terminal)):
            return state

        case .disconnected(.none):
            // A clean disconnect.
            return state == .pairing ? .failed(.linkLost) : state

        case .disconnected(.some(.pairingRequired)),
             .disconnected(.some(.authorizationRequired)),
             .disconnected(.some(.pumpRefused)):
            // Not a shape CoreBluetooth produces; nothing to conclude.
            return state
        }
    }
}

#endif

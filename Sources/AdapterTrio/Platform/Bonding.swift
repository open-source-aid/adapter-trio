import Foundation

#if canImport(CoreBluetooth)
import CoreBluetooth

// MARK: - Bonding

/// What this transport has been able to learn about bonding with the pump.
public enum BondingState: Equatable, Sendable, CustomStringConvertible {
    /// Nothing has asked for an encrypted link yet, so there is nothing to
    /// report.
    case unknown
    /// An operation hit an attribute that requires encryption, so iOS has
    /// begun pairing and is showing (or is about to show) its passkey dialog.
    case pairing
    /// The pump answered an ATT request after a pairing prompt, which it can
    /// only do over an encrypted, bonded link.
    case bonded
    case failed(BondingFailure)

    /// True while the user is expected to be looking at the pump's screen.
    public var isPairing: Bool { self == .pairing }

    public var description: String {
        switch self {
        case .unknown: return "bonding: unknown"
        case .pairing: return "bonding: pairing"
        case .bonded: return "bonding: bonded"
        case let .failed(reason): return "bonding: failed (\(reason))"
        }
    }
}

/// Why pairing did not complete, as far as CoreBluetooth says.
public enum BondingFailure: Equatable, Sendable, CustomStringConvertible {
    /// `CBError.encryptionTimedOut`. The three outcomes a user can produce —
    /// dismissing the dialog, typing the wrong number, and letting it stand
    /// until the pump gives up — all arrive here, as a disconnect carrying
    /// this one code. iOS does not distinguish them, so neither does this.
    case notCompleted
    /// `CBError.peerRemovedPairingInformation`. The pump has forgotten the
    /// bond this phone still holds; the phone's side has to be removed in
    /// Settings before pairing can succeed again.
    case peerForgotBond
    /// `CBError.tooManyLEPairedDevices`. The phone cannot store another bond.
    case tooManyPairedDevices
    /// The link went away while the dialog was up, taking the dialog with it.
    case linkLost

    public var description: String {
        switch self {
        case .notCompleted: return "not completed (cancelled, wrong code, or timed out)"
        case .peerForgotBond: return "the pump no longer holds this bond"
        case .tooManyPairedDevices: return "this phone cannot store another bond"
        case .linkLost: return "the link dropped while pairing"
        }
    }
}

#endif

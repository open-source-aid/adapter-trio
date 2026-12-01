import Foundation

/// Whether a server key is on file, asked without creating one: the keystore
/// mints an agreement key on first use, so asking for the public half of a
/// key that is not there would key the pump to a secret nobody holds.
public enum ServerKeyPresence: Sendable, Equatable, Hashable {
    case present
    case absent
    /// This build cannot tell.
    case cannotTell
}

/// Why a pairing attempt would not be made.
public enum PairingBlocker: Sendable, Equatable {
    case noPumpSelected
    case noPairingRecord
    case noServerKey
    case serverKeyUnknown
    case bondingFailed(BondingFailure)
}

public struct PairingReadiness: Sendable, Equatable {
    public let hasSelectedPump: Bool
    public let hasPairingRecord: Bool
    public let pumpSerial: String?
    public let serverKey: ServerKeyPresence
    public let bonding: BondingState

    public init(
        hasSelectedPump: Bool,
        hasPairingRecord: Bool,
        pumpSerial: String?,
        serverKey: ServerKeyPresence,
        bonding: BondingState
    ) {
        self.hasSelectedPump = hasSelectedPump
        self.hasPairingRecord = hasPairingRecord
        self.pumpSerial = pumpSerial
        self.serverKey = serverKey
        self.bonding = bonding
    }

    /// `BondingState.unknown` is deliberately not a blocker: iOS offers no
    /// way to ask whether this phone is already bonded, so it is the normal
    /// reading for a phone that bonded fine last week. See
    /// `bondIsUnconfirmed`.
    public var blockers: [PairingBlocker] {
        var blockers: [PairingBlocker] = []
        if !hasSelectedPump { blockers.append(.noPumpSelected) }
        // A missing pairing record is not a blocker: the driver bootstraps a
        // first pairing from the address alone.
        switch serverKey {
        case .present: break
        case .absent: blockers.append(.noServerKey)
        case .cannotTell: blockers.append(.serverKeyUnknown)
        }
        if case let .failed(reason) = bonding { blockers.append(.bondingFailed(reason)) }
        return blockers
    }

    /// Not a promise the pump will accept: the credential, the pump's counter
    /// and the bond are all settled on the air.
    public var canAttempt: Bool { blockers.isEmpty }

    public var bondIsUnconfirmed: Bool { bonding == .unknown }
}

/// How one attempt ended, split on the line that matters: whether anything
/// was sent, and whether the pump may now hold a key this app did not see it
/// take.
public enum PairingResult: Sendable, Equatable {
    case paired
    /// A precondition failed.
    case notAttempted(PairingBlocker)
    /// The engine refused.
    case refused(Refusal)
    /// Sent, and the pump kept the key it had.
    case failed(Failure)
    /// Sent, and no answer came back.
    case unresolved

    public var isPaired: Bool { self == .paired }

    public var isSafeToRetry: Bool {
        switch self {
        case .paired, .failed, .notAttempted, .refused: return true
        case .unresolved: return false
        }
    }
}

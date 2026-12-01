import Foundation
import PumpHostKit
import YpsoKit

/// What this *build* can be asked to do, read from the driver rather than
/// assumed.
///
/// Guideline 13's migration path is status and history first, behind a flag,
/// and delivery only after a pilot. The bindings implement that as a Cargo
/// feature: without `--features delivery` the driver's own `commands` list has
/// no bolus, no temp basal, no extended bolus and no `setBasalProfile`, and
/// `PumpHost` refuses anything outside that list before the engine sees it.
///
/// The adapter's job is to make that state *legible*. A bolus on a
/// status-only build must come back as "this build does not do that", with the
/// request untouched — not a crash, and above all not a silent success that
/// Trio would log as insulin the body never received.
public struct DeliveryCapability: Sendable, Equatable {
    /// Exactly `DriverInfo.commands`, as the linked driver declares it.
    public let commands: Set<CommandKind>
    /// The driver's `delivery` feature flag, when it declares one.
    public let deliveryFeature: Bool

    public init(driverInfo: DriverInfo) {
        commands = Set(driverInfo.commands)
        deliveryFeature = driverInfo.feature("delivery")
    }

    /// Whether the linked driver carries delivery at all, answered without a
    /// pump, a manager or a session — a device picker has none of those and
    /// still has to say truthfully what this build can do.
    ///
    /// False when no driver is linked: a build that cannot talk to a pump
    /// certainly cannot deliver through one.
    public static var isBuiltIntoThisBuild: Bool {
        guard let info = YpsoDriver.info else { return false }
        return DeliveryCapability(driverInfo: info).deliveryFeature
    }

    public init(commands: Set<CommandKind>, deliveryFeature: Bool) {
        self.commands = commands
        self.deliveryFeature = deliveryFeature
    }

    /// Commands that can increase delivery. These are the ones the `delivery`
    /// feature gates; the stop paths below are not.
    public static let deliveringCommands: Set<CommandKind> = [
        .bolus, .rateBolus, .tempBasal, .extendedBolus, .setBasalProfile, .resume
    ]

    /// Can this build start delivery at all?
    public var canDeliver: Bool { commands.contains(.bolus) || commands.contains(.tempBasal) }

    /// Stopping must work when starting does not, so these are checked
    /// separately and are expected to survive a `delivery`-off build.
    public var canStop: Bool { commands.contains(.suspend) || commands.contains(.cancelTempBasal) }

    /// Why this command would not be submitted, or nil if it would be.
    ///
    /// Called *before* `PumpHost.submit`, so a command the driver does not
    /// declare never becomes a host `Violation` — a violation is a driver bug,
    /// and a build without a feature is not one.
    public func refusalReason(for kind: CommandKind) -> TrioPumpAdapterError? {
        if commands.contains(kind) { return nil }
        if Self.deliveringCommands.contains(kind), !deliveryFeature {
            return .notBuilt(kind)
        }
        return .unsupported(kind)
    }

    public func supports(_ kind: CommandKind) -> Bool { commands.contains(kind) }
}

/// Whether there is a session, which is a first-class state and not an error.
///
/// There are two routes to `Paired`: a session blob imported from elsewhere
/// and written to `Slot::Session`, and `Command::Pair`, which agrees a new key
/// with the pump against a server key the host holds. A pump this app has been
/// given neither for is therefore unpaired until the user takes one of those
/// routes, and every delivering call has to say that rather than fail with a
/// communication error the user cannot act on.
///
/// Note that the second route needs the first: the offline pair reads the
/// pump's serial and its access code out of the stored record. A pump with no
/// record at all can only be reached by importing one.
public enum PumpPairingState: Sendable, Equatable {
    /// The engine has not finished reading its slots yet.
    case loading
    /// No session. The import screen is the next step, not a retry.
    case unpaired
    case pairing
    case paired
    /// A session exists but the device rejected its key. Re-import.
    case keyRejected
    case unknown

    public init(engineState: EngineState) {
        switch engineState {
        case .loading: self = .loading
        case .unpaired: self = .unpaired
        case .pairing: self = .pairing
        case .paired: self = .paired
        case .keyRejected: self = .keyRejected
        case .unrecognized: self = .unknown
        }
    }

    public var isPaired: Bool { self == .paired }

    /// What a `PumpManager` call is answered with when there is no session.
    public var adapterError: TrioPumpAdapterError? {
        isPaired ? nil : .notPaired
    }

    public var localizedDescription: String {
        switch self {
        case .loading: return "Reading pump state"
        case .unpaired: return "No pairing imported"
        case .pairing: return "Pairing"
        case .paired: return "Paired"
        case .keyRejected: return "Pairing rejected by pump"
        case .unknown: return "Unknown"
        }
    }
}

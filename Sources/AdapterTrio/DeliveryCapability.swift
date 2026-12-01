import Foundation

/// What this *build* can be asked to do, read from the driver rather than
/// assumed.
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
    public static var isBuiltIntoThisBuild: Bool {
        guard let info = TrioPumpManager.selection.info else { return false }
        return DeliveryCapability(driverInfo: info).deliveryFeature
    }

    public init(commands: Set<CommandKind>, deliveryFeature: Bool) {
        self.commands = commands
        self.deliveryFeature = deliveryFeature
    }

    /// Commands that can increase delivery.
    public static let deliveringCommands: Set<CommandKind> = [
        .bolus, .rateBolus, .tempBasal, .extendedBolus, .setBasalProfile, .resume
    ]

    /// Can this build start delivery at all?
    public var canDeliver: Bool { commands.contains(.bolus) || commands.contains(.tempBasal) }

    /// Stopping must work when starting does not, so these are checked
    /// separately and are expected to survive a `delivery`-off build.
    public var canStop: Bool { commands.contains(.suspend) || commands.contains(.cancelTempBasal) }

    /// Why this command would not be submitted, or nil if it would be.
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
public enum PumpPairingState: Sendable, Equatable {
    /// The engine has not finished reading its slots yet.
    case loading
    /// No session.
    case unpaired
    case pairing
    case paired
    /// A session exists but the device rejected its key.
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

import Foundation

/// One advertisement a linked driver claimed, ready to be listed.
public struct DiscoveredPump: Sendable, Identifiable, Hashable {
    public let advertisement: Advertisement
    public let match: DriverMatch

    public init(advertisement: Advertisement, match: DriverMatch) {
        self.advertisement = advertisement
        self.match = match
    }

    /// Stable across re-advertisements, so a list does not reshuffle while
    /// the user is reading it.
    public var id: String { advertisement.address.map { String(format: "%02X", $0) }.joined() }

    public var advertisedName: String? {
        guard let name = advertisement.name, !name.isEmpty else { return nil }
        return name
    }

    public var variantName: String { match.variant.name }
}

/// Where a candidate pairing came from.
public enum SessionImportSource: Sendable, Hashable {
    case link(URL)
    case file(URL)
}

/// Everything a settings screen renders, in one `Sendable` value: the host is
/// an actor and the screen is on the main actor.
public struct PumpSnapshot: Sendable, Equatable {
    public let engineState: EngineState
    public let status: PumpStatus?
    public let lastCommunication: Date?
    public let serial: UInt32?

    public init(
        engineState: EngineState,
        status: PumpStatus? = nil,
        lastCommunication: Date? = nil,
        serial: UInt32? = nil
    ) {
        self.engineState = engineState
        self.status = status
        self.lastCommunication = lastCommunication
        self.serial = serial
    }

    public var isPaired: Bool { engineState == .paired }
}

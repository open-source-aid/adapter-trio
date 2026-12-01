import Foundation

public enum ServerKeyImportError: Error, Hashable, Sendable, CustomStringConvertible {
    case notAServerKeyLink
    case couldNotBeRead
    case noKeyForThisPump
    /// The bundle opened and names more than one pump, so which pump the key
    /// is for is not decidable here.
    case severalPumpsInThisTransfer
    /// This device's keystore would not take the key, or would not give the
    /// same key back.
    case couldNotStore
    case alreadyUsed

    public var description: String {
        switch self {
        case .notAServerKeyLink:
            return "this link is not a pump key transfer"
        case .couldNotBeRead:
            return "this transfer could not be read; ask for a new link"
        case .noKeyForThisPump:
            return "this transfer carries no pump key"
        case .severalPumpsInThisTransfer:
            return "this transfer covers more than one pump; export just one"
        case .couldNotStore:
            return "this device's keystore would not hold the key"
        case .alreadyUsed:
            return "this transfer link has already been used; ask for a new one"
        }
    }
}

/// The name the host files a pump's server key under. The host chooses it and
/// hands it to the driver with the pair command, so the driver never spells
/// it.
public enum HostKeyRef {
    public static func server(forSerial serial: String) -> String { "server.\(serial)" }
}

public struct ImportedServerKey: Sendable, Hashable {
    public let serial: String
    public let slot: Int
    public let fingerprint: String
    public let protection: HostKeyProtection
    /// What the user has to be told, because the key arrived as a link.
    public let exposure: SessionExposure
    public let address: Data?

    public init(
        serial: String,
        slot: Int,
        fingerprint: String,
        protection: HostKeyProtection,
        address: Data? = nil,
        exposure: SessionExposure = .travelledThroughTheSystem
    ) {
        self.serial = serial
        self.slot = slot
        self.fingerprint = fingerprint
        self.protection = protection
        self.address = address
        self.exposure = exposure
    }

    public var keyRef: String { HostKeyRef.server(forSerial: serial) }
}

/// How a driver's own key-transfer format is reached. One conformer per
/// format; the host never parses a link itself.
public protocol ServerKeyIntake: Sendable {
    func looksLikeOne(_ url: URL) -> Bool
    /// Files nothing and burns nothing, so a following `take` still works.
    func inspect(link url: URL) async throws -> ImportedServerKey
    @discardableResult
    func take(link url: URL) async throws -> ImportedServerKey
    func hasConsumed(_ url: URL) async -> Bool
}

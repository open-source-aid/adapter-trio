import Foundation

// The half of `PumpUIDriver` that is not the engine.

/// Everything the setup screens need that is not the engine.
public protocol PumpSetupEnvironment: AnyObject, Sendable {
    /// What the linked driver declares, or nil when this build has none.
    var driverInfo: DriverInfo? { get }

    func discoveredPumps() -> AsyncStream<DiscoveredPump>
    func stopDiscovery() async
    func select(_ pump: DiscoveredPump) async throws

    var bondingState: BondingState { get async }
    func bondingStates() -> AsyncStream<BondingState>
    func beginBonding() async

    /// A link the app took from the operating system before the setup flow
    /// was on screen, handed over once.
    func claimWaitingLink() async -> URL?

    func importSession(from source: SessionImportSource) async throws -> ImportedSession
    /// Reads the link and reports the pump it names, filing nothing and
    /// spending nothing.
    func inspectServerKeyLink(_ link: URL) async throws -> ImportedServerKey
    func importServerKey(from link: URL) async throws -> ImportedServerKey

    var keyProtection: HostKeyProtection { get async }

    /// Whether a server key is already filed for `serial`, asked **without
    /// creating one**.
    func serverKeyPresence(forSerial serial: String) async -> ServerKeyPresence
}

public extension PumpSetupEnvironment {
    /// Nothing waiting.
    func claimWaitingLink() async -> URL? { nil }

    /// Fails closed.
    func serverKeyPresence(forSerial _: String) async -> ServerKeyPresence { .cannotTell }
}

/// `matchAdvertisement`, as the scan screen needs it.
public enum DiscoveredPumpFilter {
    /// The advertisement as a `DiscoveredPump`, or nil when no linked driver
    /// claimed it.
    public static func claimed(_ advertisement: Advertisement, driverId: String? = nil) -> DiscoveredPump? {
        let matches = matchAdvertisement(advertisement: advertisement)
        guard let match = driverId.map({ id in matches.first { $0.driverId == id } }) ?? matches.first else {
            return nil
        }
        return DiscoveredPump(advertisement: advertisement, match: match)
    }
}

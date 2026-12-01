import Foundation

/// What a driver's setup and settings screens need from the thing that owns
/// the pump.
public protocol PumpUIDriver: AnyObject, Sendable {
    /// nil when no driver for this pump is linked into the build.
    var driverInfo: DriverInfo? { get }

    /// A link the app took from the OS before this flow was on screen.
    func claimWaitingLink() async -> URL?

    /// Tearing the stream down stops the scan.
    func discoveredPumps() -> AsyncStream<DiscoveredPump>
    func stopDiscovery() async
    func select(_ pump: DiscoveredPump) async throws
    /// The pump a transfer names, without a scan.
    func adopt(address: Data, serial: String) async throws

    var bondingState: BondingState { get async }
    func bondingStates() -> AsyncStream<BondingState>
    /// There is no `pair` on `CBCentralManager`: bonding begins when an
    /// operation hits an attribute that demands encryption.
    func beginBonding() async

    /// - Throws: `SessionImportError`, whose `description` is the whole of
    /// what a screen may show. See `refusalText(for:)`.
    func importSession(from source: SessionImportSource) async throws -> ImportedSession

    /// Report the pump a server-key link is for, filing and spending nothing.
    func inspectServerKeyLink(_ link: URL) async throws -> ImportedServerKey
    /// File the key.
    func importServerKey(from link: URL) async throws -> ImportedServerKey
    var keyProtection: HostKeyProtection { get async }

    /// Asking costs nothing and sends nothing — in particular it must not
    /// create a server key while looking for one.
    func pairingReadiness() async -> PairingReadiness
    /// One shot.
    func pairPump() async -> PairingResult
    /// Where the last failed pairing stopped: UUIDs and byte counts, never
    /// payloads.
    func lastPairingTrace() async -> [String]

    /// The driver polls rather than subscribing, so this decides how quickly
    /// a suspension or a pump-side bolus becomes visible, and what it costs
    /// in battery.
    var statusRefreshInterval: TimeInterval { get async }
    func setStatusRefreshInterval(_ seconds: TimeInterval) async
    var statusRefreshChoices: [TimeInterval] { get }

    /// How many empty algorithm runs in a row may pass before the cancel
    /// built from that emptiness is obeyed and the pump gets its own schedule
    /// back.
    var basalFallbackCycles: Int { get async }
    func setBasalFallbackCycles(_ count: Int) async
    var basalFallbackChoices: [Int] { get }

    /// Minutes, and delivery waits behind it.
    func syncPumpLog() async -> String

    func snapshot() async -> PumpSnapshot
    func snapshotUpdates() -> AsyncStream<PumpSnapshot>
    func unpair() async throws
}

public extension PumpUIDriver {
    func claimWaitingLink() async -> URL? { nil }
}

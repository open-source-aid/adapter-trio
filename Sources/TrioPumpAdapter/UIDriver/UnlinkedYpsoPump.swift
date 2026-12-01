import Foundation
import PumpHostKit
import YpsoKitUI

/// The seam, answered by a build that has no pump to answer for.
///
/// `TrioPumpManager` cannot be created when the driver is not linked — an
/// engine is the first thing its initialiser needs — so the setup screens
/// still need something to talk to in exactly that case. This is it, and
/// every member of it tells the truth:
///
/// * `driverInfo` is nil, which the scan screen renders as "this build cannot
///   talk to this pump" rather than as an empty list that might still fill.
/// * the snapshot is `.unpaired`, which it is, and which the settings screen
///   says in one sentence instead of a screen of empty rows.
/// * both imports refuse with the host's own errors, unwrapped.
///
/// It is not a mock and it is not a preview fixture: nothing here invents a
/// pump, a serial, a status or a bond.
public final class UnlinkedYpsoPump: YpsoPumpUIDriver, Sendable {
    private let environment = UnconfiguredSetupEnvironment()

    public init() {}

    public var driverInfo: DriverInfo? { environment.driverInfo }

    public func discoveredPumps() -> AsyncStream<DiscoveredPump> { environment.discoveredPumps() }
    public func stopDiscovery() async { await environment.stopDiscovery() }
    public func select(_ pump: DiscoveredPump) async throws { try await environment.select(pump) }
    /// No manager, so nothing to record it on.
    public var statusRefreshInterval: TimeInterval { get async { 10 } }
    public func setStatusRefreshInterval(_: TimeInterval) async {}
    public var statusRefreshChoices: [TimeInterval] { [5, 10, 30, 60, 300] }
    public var basalFallbackCycles: Int { get async { 3 } }
    public func setBasalFallbackCycles(_: Int) async {}
    public var basalFallbackChoices: [Int] { [0, 1, 2, 3, 4, 5, 6] }
    public func syncPumpLog() async -> String { "" }

    public func lastPairingTrace() async -> [String] { [] }

    public func adopt(address _: Data, serial _: String) async throws {
        throw TrioPumpAdapterError.driverNotLinked
    }

    public var bondingState: BondingState { get async { await environment.bondingState } }
    public func bondingStates() -> AsyncStream<BondingState> { environment.bondingStates() }
    public func beginBonding() async { await environment.beginBonding() }

    public func importSession(from source: SessionImportSource) async throws -> ImportedSession {
        try await environment.importSession(from: source)
    }

    public func inspectServerKeyLink(_ link: URL) async throws -> ImportedServerKey {
        try await environment.inspectServerKeyLink(link)
    }

    public func importServerKey(from link: URL) async throws -> ImportedServerKey {
        try await environment.importServerKey(from: link)
    }

    public var keyProtection: HostKeyProtection { get async { await environment.keyProtection } }

    /// Nothing was ever selected, stored or filed, and there is no engine to
    /// ask. Every line of the checklist is false, so the pairing screen shows
    /// why rather than an inert button.
    public func pairingReadiness() async -> YpsoPairingReadiness {
        YpsoPairingReadiness(
            hasSelectedPump: false,
            hasPairingRecord: false,
            pumpSerial: nil,
            serverKey: await environment.serverKeyPresence(forSerial: ""),
            bonding: await environment.bondingState
        )
    }

    /// Refused here, with the first thing that is missing. Nothing is sent,
    /// because there is nothing to send it over.
    public func pairPump() async -> YpsoPairingResult {
        .notAttempted(await pairingReadiness().blockers.first ?? .noPumpSelected)
    }

    public func snapshot() async -> YpsoPumpSnapshot { YpsoPumpSnapshot(engineState: .unpaired) }

    public func snapshotUpdates() -> AsyncStream<YpsoPumpSnapshot> {
        AsyncStream { continuation in
            continuation.yield(YpsoPumpSnapshot(engineState: .unpaired))
            continuation.finish()
        }
    }

    /// Nothing was ever stored, so there is nothing to erase and nothing to
    /// refuse.
    public func unpair() async throws {}
}

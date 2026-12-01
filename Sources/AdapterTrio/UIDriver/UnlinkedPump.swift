import Foundation

/// The seam, answered by a build that has no pump to answer for.
public final class UnlinkedPump: PumpUIDriver, Sendable {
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
    /// ask.
    public func pairingReadiness() async -> PairingReadiness {
        PairingReadiness(
            hasSelectedPump: false,
            hasPairingRecord: false,
            pumpSerial: nil,
            serverKey: await environment.serverKeyPresence(forSerial: ""),
            bonding: await environment.bondingState
        )
    }

    /// Refused here, with the first thing that is missing.
    public func pairPump() async -> PairingResult {
        .notAttempted(await pairingReadiness().blockers.first ?? .noPumpSelected)
    }

    public func snapshot() async -> PumpSnapshot { PumpSnapshot(engineState: .unpaired) }

    public func snapshotUpdates() -> AsyncStream<PumpSnapshot> {
        AsyncStream { continuation in
            continuation.yield(PumpSnapshot(engineState: .unpaired))
            continuation.finish()
        }
    }

    /// Nothing was ever stored, so there is nothing to erase and nothing to
    /// refuse.
    public func unpair() async throws {}
}

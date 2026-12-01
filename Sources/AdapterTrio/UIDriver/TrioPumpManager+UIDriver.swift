import Foundation

// `PumpUIDriver`, satisfied against the real session.

extension TrioPumpManager: PumpUIDriver {
    // MARK: - Driver

    public var driverInfo: DriverInfo? { setupEnvironment.driverInfo }

    // MARK: - Scan and select

    public func discoveredPumps() -> AsyncStream<DiscoveredPump> {
        setupEnvironment.discoveredPumps()
    }

    public func stopDiscovery() async {
        await setupEnvironment.stopDiscovery()
    }

    /// Remember the chosen pump, in the environment *and* in the state that
    /// survives a relaunch.
    public func select(_ pump: DiscoveredPump) async throws {
        try await setupEnvironment.select(pump)
        store {
            // The driver's own address when it derives one: that is what a
            // pairing record holds, and what a later scan will match.
            $0.pumpAddress = pump.match.address ?? pump.advertisement.address
            $0.variantId = pump.match.variant.id
        }
    }

    public func adopt(address: Data, serial: String) async throws {
        store {
            $0.pumpAddress = address
            $0.pumpSerial = serial
        }
    }

    // MARK: - Bonding

    public var bondingState: BondingState {
        get async { await setupEnvironment.bondingState }
    }

    public func bondingStates() -> AsyncStream<BondingState> {
        setupEnvironment.bondingStates()
    }

    public func beginBonding() async {
        await setupEnvironment.beginBonding()
    }

    // MARK: - A link the app is holding

    /// Forwarded, and nothing more.
    public func claimWaitingLink() async -> URL? {
        await setupEnvironment.claimWaitingLink()
    }

    // MARK: - Importing

    /// - Throws: `SessionImportError`, unwrapped and unannotated.
    public func importSession(from source: SessionImportSource) async throws -> ImportedSession {
        let imported = try await setupEnvironment.importSession(from: source)
        // Returning at all means a fresh engine came up `.paired` on these
        // bytes — `SessionImport` throws otherwise — so the stored session is
        // a pairing.
        store { $0.pumpSerial = String(imported.serial) }
        confirmPairing()
        return imported
    }

    /// - Throws: `ServerKeyImportError`, unwrapped and unannotated.
    public func inspectServerKeyLink(_ link: URL) async throws -> ImportedServerKey {
        try await setupEnvironment.inspectServerKeyLink(link)
    }

    public func importServerKey(from link: URL) async throws -> ImportedServerKey {
        try await setupEnvironment.importServerKey(from: link)
    }

    public var keyProtection: HostKeyProtection {
        get async { await setupEnvironment.keyProtection }
    }

    // MARK: - Pairing

    /// Everything the pairing screen needs to know before it offers a button.
    public func pairingReadiness() async -> PairingReadiness {
        let (address, serial) = lock.withLock { (state.pumpAddress, state.pumpSerial) }
        let stored = await session.hasStoredSession()
        let serverKey: ServerKeyPresence = if let serial {
            await setupEnvironment.serverKeyPresence(forSerial: serial)
        } else {
            // With no serial there is no `KeyRef` to ask about.
            .cannotTell
        }
        return PairingReadiness(
            hasSelectedPump: address?.isEmpty == false,
            hasPairingRecord: stored == true,
            pumpSerial: serial,
            serverKey: serverKey,
            bonding: await setupEnvironment.bondingState
        )
    }

    /// Pair this pump, once.
    public func pairPump() async -> PairingResult {
        // Pairing runs on a manager the app has not started yet, so the
        // transcript would otherwise miss the one exchange worth logging.
        Self.deviceLogSink = { [weak self] line in self?.log(level: 1, line: line) }
        // The pairing record holds an address CoreBluetooth cannot reach on
        // its own.
        await bindPumpAddress()
        let readiness = await pairingReadiness()
        if let blocker = readiness.blockers.first { return .notAttempted(blocker) }
        guard
            let address = lock.withLock({ state.pumpAddress }),
            let serial = readiness.pumpSerial
        else {
            // `blockers` is empty, so both of these are present. Belt and
            // braces around the one call that cannot be taken back.
            return .notAttempted(.noPumpSelected)
        }

        let run = await session.pair(address: address, serverKey: ServerKeyImport.keyRef(forSerial: serial))
        apply(events: run.events)
        return await settle(run.result)
    }

    /// Turn the command's result into what the screen is told, and leave this
    /// manager's idea of the pairing where the *store* now is.
    @MainActor public internal(set) static var lastPairingTrace: [String] = []

    public var statusRefreshInterval: TimeInterval { get async { pollInterval } }

    public func setStatusRefreshInterval(_ seconds: TimeInterval) async {
        pollInterval = seconds
        startPolling()
    }

    public var statusRefreshChoices: [TimeInterval] { Self.statusRefreshChoices }

    // The fallback count is the app's, not this pump's — it decides what the
    // loop does when the algorithm produces nothing, which no driver can
    // know.
    public var basalFallbackCycles: Int { get async { Self.basalFallbackAccess?.read() ?? 3 } }

    public func setBasalFallbackCycles(_ count: Int) async {
        Self.basalFallbackAccess?.write(count)
    }

    public var basalFallbackChoices: [Int] { [0, 1, 2, 3, 4, 5, 6] }

    public func syncPumpLog() async -> String { await scanPumpLog() }

    public func lastPairingTrace() async -> [String] { await MainActor.run { Self.lastPairingTrace } }

    private func settle(_ result: CommandResult) async -> PairingResult {
        switch result {
        case .completed,
             .approximated:
            confirmPairing()
            return .paired

        case let .refused(refusal):
            await adoptEngineState()
            return .refused(refusal)

        case let .failed(failure):
            await adoptEngineState()
            let trace = await session.transcriptTail(16)
            await MainActor.run { Self.lastPairingTrace = trace }
            return .failed(failure)

        case .uncertain:
            // The pump may hold the new key.
            await adoptEngineState()
            return .unresolved

        case let .notSubmitted(error):
            // The adapter stopped it before the engine saw it: a build whose
            // driver does not declare `pair`, or a host violation thrown
            // before anything was handed over.
            return .refused(error == .notPaired ? .notPaired : .unsupported)
        }
    }

    /// Release the stored-pairing latch and take the engine's word again.
    private func adoptEngineState() async {
        releasePairingLatch()
        applyEngineState(await session.currentEngineState())
    }

    // MARK: - Settings

    public func snapshot() async -> PumpSnapshot {
        let engineState = await session.currentEngineState()
        applyEngineState(engineState)
        return currentUISnapshot()
    }

    /// The same value, every time anything in it changes.
    public func snapshotUpdates() -> AsyncStream<PumpSnapshot> {
        AsyncStream { continuation in
            let id = addSnapshotContinuation(continuation)
            continuation.yield(currentUISnapshot())
            continuation.onTermination = { [weak self] _ in
                self?.removeSnapshotContinuation(id)
            }
        }
    }

    /// Erase `Slot.session` and come back unpaired.
    public func unpair() async throws {
        try await session.eraseSessionSlot()
        await session.stop()
        store {
            $0.pumpSerial = nil
            $0.pumpAddress = nil
            $0.lastSync = nil
            $0.lastHistorySequence = 0
            $0.basalProfile = []
        }
        forgetPairing()
    }
}

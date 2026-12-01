import Foundation
import PumpHostKit
import YpsoKitUI

// `YpsoPumpUIDriver`, satisfied against the real session.
//
// `YpsoKitUI` has no LoopKit dependency and no pump: it talks to one protocol
// and this is the conformance that ships. The split is the one the seam
// documents:
//
// * `snapshot()`, `snapshotUpdates()` and `unpair()` are the engine's, and
//   they go through `PumpHostSession` — the single path to it. Nothing here
//   opens a second one.
// * scanning, bonding and the two imports happen before there is anything to
//   drive, and go to `PumpSetupEnvironment`.
//
// Nothing in this file embellishes. The two import methods throw the host's
// own errors unwrapped, because the screens render those errors' descriptions
// and nothing else; `discoveredPumps()` yields only what a driver claimed,
// because the UI does no matching; and `snapshot()` reports the engine state
// the engine is actually in, which for a pump with no imported pairing is
// `.unpaired` — permanently, and correctly.

extension TrioPumpManager: YpsoPumpUIDriver {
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
    ///
    /// The address is what a connect needs and the variant is what an engine
    /// is built from, so both are kept. The serial is not taken from the
    /// advertised name: the pump reports its own in `Event.deviceInfo`, and a
    /// name is not an identity.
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

    /// Forwarded, and nothing more. The app holds the link, the environment
    /// hands it over once, and the flow spends it through the imports below —
    /// which is the same single path, and the same single burn list, as a
    /// link that arrives while the flow is already on screen.
    public func claimWaitingLink() async -> URL? {
        await setupEnvironment.claimWaitingLink()
    }

    // MARK: - Importing

    /// - Throws: `SessionImportError`, unwrapped and unannotated.
    public func importSession(from source: SessionImportSource) async throws -> ImportedSession {
        let imported = try await setupEnvironment.importSession(from: source)
        // Returning at all means a fresh engine came up `.paired` on these
        // bytes — `SessionImport` throws otherwise — so the stored session is
        // a pairing. The engine this manager is driving loaded its slots
        // before the write and will not see it until the manager is rebuilt,
        // which is why this is recorded rather than re-read.
        store { $0.pumpSerial = String(imported.serial) }
        confirmPairing()
        return imported
    }

    /// - Throws: `ServerKeyImportError`, unwrapped and unannotated.
    ///
    /// Filing a server key is *not* pairing, and this does not pretend it is:
    /// nothing is sent to the pump, nothing is written to `Slot.session`, and
    /// the pairing state is unchanged by this call. It is the step before
    /// `pairPump()`, which is where the key is finally used. The import
    /// screen says the same thing from its end.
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
    ///
    /// Reads four facts and sends nothing:
    ///
    /// * **a chosen pump** — `select()` stored its address, and the engine
    ///   connects to that address directly;
    /// * **a pairing record** — `Slot.session` is not empty. The engine takes
    ///   the pump's serial and the authorization password out of it, and
    ///   refuses `notPaired` without it. This adapter cannot supply either;
    /// * **a server key** — filed under `server.<serial>` by
    ///   `ServerKeyImport`, asked of the keystore's own existence check so
    ///   that looking does not create one;
    /// * **the bond** — as `BondingState`, unflattened. `.unknown` is not a
    ///   blocker: iOS offers no way to ask whether a bond exists, so a phone
    ///   that bonded last week reports `.unknown` today.
    ///
    /// The serial is the one this app stored when the pairing record was
    /// imported, not one read off an advertised name: the key was filed under
    /// a serial the user typed, and these two have to be the same number or
    /// the `KeyRef` names nothing.
    public func pairingReadiness() async -> YpsoPairingReadiness {
        let (address, serial) = lock.withLock { (state.pumpAddress, state.pumpSerial) }
        let stored = await session.hasStoredSession()
        let serverKey: ServerKeyPresence = if let serial {
            await setupEnvironment.serverKeyPresence(forSerial: serial)
        } else {
            // With no serial there is no `KeyRef` to ask about. That is not
            // "no key": it is the same gap `noPairingRecord` names, and it is
            // reported as unanswerable rather than as an absence.
            .cannotTell
        }
        return YpsoPairingReadiness(
            hasSelectedPump: address?.isEmpty == false,
            hasPairingRecord: stored == true,
            pumpSerial: serial,
            serverKey: serverKey,
            bonding: await setupEnvironment.bondingState
        )
    }

    /// Pair this pump, once.
    ///
    /// The whole of the safety of this call is in the order it does things:
    ///
    /// 1. read the preconditions and stop on the first one that fails, having
    ///    sent nothing — in particular stop when no server key is on file,
    ///    because the keystore would otherwise mint one and the pump would be
    ///    keyed to a secret nobody holds;
    /// 2. submit `Command.pair` through the session's FIFO gate, like every
    ///    other command. There is no second path to the engine;
    /// 3. report the outcome as it was, and reconcile what this manager says
    ///    about the pairing with what is now stored.
    ///
    /// Nothing here retries, and nothing here turns an `Outcome.unknown` into
    /// a second attempt.
    public func pairPump() async -> YpsoPairingResult {
        // Pairing runs on a manager the app has not started yet, so the
        // transcript would otherwise miss the one exchange worth logging.
        Self.deviceLogSink = { [weak self] line in self?.log(level: 1, line: line) }
        // The pairing record holds an address CoreBluetooth cannot reach on
        // its own. Tie it to a scanned peripheral first.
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
    ///
    /// An offline pair writes `Slot.session` itself and installs the new key
    /// on the live engine, so after a success the two agree and the latch can
    /// say `.paired` the way a confirmed import does. After anything else the
    /// engine is the authority again — it may have erased the slot it had, or
    /// gone to `.keyRejected`, and a latch left over from an earlier import or
    /// unpair would hide that. So the latch is released and the engine is
    /// re-read.
    /// Where the last failed pairing stopped, for a screen to show. Redacted
    /// by construction: UUIDs and byte counts, never payloads.
    @MainActor public internal(set) static var lastPairingTrace: [String] = []

    public var statusRefreshInterval: TimeInterval { get async { pollInterval } }

    public func setStatusRefreshInterval(_ seconds: TimeInterval) async {
        pollInterval = seconds
        startPolling()
    }

    public var statusRefreshChoices: [TimeInterval] { Self.statusRefreshChoices }

    // The fallback count is the app's, not this pump's — it decides what the
    // loop does when the algorithm produces nothing, which no driver can
    // know. It is only *shown* here, on the screen the user associates with
    // the pump, so the adapter forwards rather than stores.
    public var basalFallbackCycles: Int { get async { Self.basalFallbackAccess?.read() ?? 3 } }

    public func setBasalFallbackCycles(_ count: Int) async {
        Self.basalFallbackAccess?.write(count)
    }

    public var basalFallbackChoices: [Int] { [0, 1, 2, 3, 4, 5, 6] }

    public func syncPumpLog() async -> String { await scanPumpLog() }

    public func lastPairingTrace() async -> [String] { await MainActor.run { Self.lastPairingTrace } }

    private func settle(_ result: CommandResult) async -> YpsoPairingResult {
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
            // The pump may hold the new key. The engine's own state and the
            // stored session are the truth from here, and they are re-read
            // rather than asserted.
            await adoptEngineState()
            return .unresolved

        case let .notSubmitted(error):
            // The adapter stopped it before the engine saw it: a build whose
            // driver does not declare `pair`, or a host violation thrown
            // before anything was handed over. Nothing was sent.
            return .refused(error == .notPaired ? .notPaired : .unsupported)
        }
    }

    /// Release the stored-pairing latch and take the engine's word again.
    private func adoptEngineState() async {
        releasePairingLatch()
        applyEngineState(await session.currentEngineState())
    }

    // MARK: - Settings

    public func snapshot() async -> YpsoPumpSnapshot {
        let engineState = await session.currentEngineState()
        applyEngineState(engineState)
        return currentUISnapshot()
    }

    /// The same value, every time anything in it changes.
    ///
    /// Fed by the engine's own events, which reach this manager through
    /// `PumpHostSession`'s observer — which drains `PumpHost` rather than
    /// copying it. Nothing polls, and there is no second subscription to the
    /// engine: a screen watching this is watching the same events the status
    /// is built from.
    public func snapshotUpdates() -> AsyncStream<YpsoPumpSnapshot> {
        AsyncStream { continuation in
            let id = addSnapshotContinuation(continuation)
            continuation.yield(currentUISnapshot())
            continuation.onTermination = { [weak self] _ in
                self?.removeSnapshotContinuation(id)
            }
        }
    }

    /// Erase `Slot.session` and come back unpaired.
    ///
    /// The slot is the whole of the pairing: nothing else written by an import
    /// is a credential, and the monotonic slots are deliberately left alone —
    /// `.counters` and `.nonceState` are what keep a nonce from being reused
    /// under a key that is still live, and erasing them to "start clean" is
    /// the one way removing a pairing could cause a nonce reuse.
    ///
    /// The engine that is already running keeps the session it loaded until
    /// the manager is rebuilt; what is reported from here on is the erased
    /// state, because that is what a relaunch will find and what the user
    /// asked for. The host loop is stopped so nothing further is commanded.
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

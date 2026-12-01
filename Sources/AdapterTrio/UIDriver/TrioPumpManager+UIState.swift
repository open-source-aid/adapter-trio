import Foundation

// The state behind the UI seam: the snapshot the settings screen renders, the
// stream of them, and the one sentence a status surface is allowed to say.

public extension TrioPumpManager {
    /// The setup screens' half of the seam.
    var setupEnvironment: any PumpSetupEnvironment {
        get { lock.withLock { environment } }
        set {
            lock.withLock { environment = newValue }
            publishSnapshot()
        }
    }

    /// Everything `PumpSnapshot` carries, read once under the lock.
    func currentUISnapshot() -> PumpSnapshot {
        lock.withLock { unlockedSnapshot() }
    }

    /// The one thing a Trio status surface has to say about this pump, as a
    /// value rather than as a `DeviceStatusHighlight`.
    var statusNotice: TrioPumpStatusNotice {
        let (pairing, uncertain, capability, suspended) = lock.withLock {
            (
                pairingState,
                cachedStatus.deliveryIsUncertain,
                capability,
                cachedStatus.basalDeliveryState?.isSuspended ?? false
            )
        }
        if !pairing.isPaired { return .notPaired(pairing.localizedDescription) }
        if uncertain { return .deliveryUncertain }
        // A stopped pump delivers nothing at all, basal included.
        if suspended { return .suspended }
        if !capability.canDeliver { return .readOnly }
        return .none
    }
}

/// What a status surface shows for this pump, and why.
public enum TrioPumpStatusNotice: Sendable, Equatable {
    /// No session has been imported — or the pump rejected the one there is.
    case notPaired(String)
    /// An `Outcome.unknown` is latched.
    case deliveryUncertain
    /// The pump is stopped.
    case suspended
    /// This build of the bindings has no `delivery` feature: status and
    /// history work, and nothing can be commanded.
    case readOnly
    /// Nothing to say.
    case none
}

extension TrioPumpManager {
    /// Called with the engine state every time one is read or reported.
    func applyEngineState(_ state: EngineState) {
        let changed: Bool = lock.withLock {
            // Once the stored session has changed under a settled engine, the
            // engine's own state is no longer the truth about this pump.
            guard storedPairing == nil, engineState != state else { return false }
            engineState = state
            pairingState = PumpPairingState(engineState: state)
            return true
        }
        guard changed else { return }
        updateStatus { _ in }
        publishSnapshot()
    }

    /// Remember that the pump answered, for the "last communication" row.
    func noteCommunication(at date: Date = Date()) {
        lock.withLock { lastCommunication = date }
    }

    /// After `unpair()`: nothing is stored, so nothing is paired.
    func forgetPairing() {
        lock.withLock {
            storedPairing = .unpaired
            engineState = .unpaired
            pairingState = .unpaired
            lastPumpStatus = nil
            lastCommunication = nil
        }
        updateStatus { _ in }
        publishSnapshot()
    }

    /// Give the engine back the last word.
    func releasePairingLatch() {
        lock.withLock { storedPairing = nil }
    }

    /// A pairing was imported and confirmed.
    func confirmPairing() {
        lock.withLock {
            storedPairing = .paired
            engineState = .paired
            pairingState = .paired
        }
        updateStatus { _ in }
        publishSnapshot()
    }

    func addSnapshotContinuation(_ continuation: AsyncStream<PumpSnapshot>.Continuation) -> UUID {
        let id = UUID()
        lock.withLock { snapshotContinuations[id] = continuation }
        return id
    }

    func removeSnapshotContinuation(_ id: UUID) {
        lock.withLock { _ = snapshotContinuations.removeValue(forKey: id) }
    }

    /// Hand the current snapshot to everyone watching.
    func publishSnapshot() {
        let (snapshot, continuations) = lock.withLock {
            (unlockedSnapshot(), Array(snapshotContinuations.values))
        }
        for continuation in continuations { continuation.yield(snapshot) }
    }

    /// Caller holds `lock`.
    private func unlockedSnapshot() -> PumpSnapshot {
        PumpSnapshot(
            engineState: engineState,
            status: lastPumpStatus,
            lastCommunication: lastCommunication,
            serial: state.pumpSerial.flatMap(UInt32.init)
        )
    }
}

extension TrioPumpManager {
    /// The stored-pairing latch, read under the lock.
    var storedPairingForTesting: EngineState? { lock.withLock { storedPairing } }
}

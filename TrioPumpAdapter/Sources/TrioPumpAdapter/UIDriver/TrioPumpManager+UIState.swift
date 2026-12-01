import Foundation
import PumpHostKit
import YpsoKitUI

// The state behind the UI seam: the snapshot the settings screen renders, the
// stream of them, and the one sentence a status surface is allowed to say.
//
// All of it is lock-guarded and read synchronously, exactly like the
// `PumpManagerStatus` snapshot beside it. Commands flow in through the
// session; state flows out as a value. The two never swap roles.

public extension TrioPumpManager {
    /// The setup screens' half of the seam. Settable so the app can hand over
    /// the real one — CoreBluetooth, the keychain and its own transfer format
    /// — once it has built it.
    var setupEnvironment: any PumpSetupEnvironment {
        get { lock.withLock { environment } }
        set {
            lock.withLock { environment = newValue }
            publishSnapshot()
        }
    }

    /// Everything `YpsoPumpSnapshot` carries, read once under the lock.
    func currentUISnapshot() -> YpsoPumpSnapshot {
        lock.withLock { unlockedSnapshot() }
    }

    /// The one thing a Trio status surface has to say about this pump, as a
    /// value rather than as a `DeviceStatusHighlight`.
    ///
    /// It is here, and not in the `PumpManagerUI` conformance, because
    /// `LoopKitUI` cannot be built on a Mac and this is the half that must be
    /// testable without one. `TrioPumpAdapterUI` turns it into a highlight and
    /// does nothing else with it.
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
        // A stopped pump delivers nothing at all, basal included. It is the
        // pump's own state rather than a fault, but it is the single most
        // important thing a status surface can say: until it is cleared, no
        // insulin is being given and nothing Loop decides will be enacted.
        if suspended { return .suspended }
        if !capability.canDeliver { return .readOnly }
        return .none
    }
}

/// What a status surface shows for this pump, and why.
///
/// Three of the four cases are states this driver is *expected* to be in, not
/// faults: a pump with no imported pairing can never be commanded until one
/// arrives, and a build without the `delivery` feature can never start
/// delivery at all. Both are reported; neither is faked, and neither is a
/// crash.
public enum TrioPumpStatusNotice: Sendable, Equatable {
    /// No session has been imported — or the pump rejected the one there is.
    /// The string is `PumpPairingState.localizedDescription`.
    case notPaired(String)
    /// An `Outcome.unknown` is latched. Nothing will be resent.
    case deliveryUncertain
    /// The pump is stopped. No insulin is being delivered, basal included.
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
            // Once the stored session has changed under a settled engine,
            // the engine's own state is no longer the truth about this pump.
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
    ///
    /// `storedPairing` is a latch set when the store moved *underneath* a
    /// settled engine — an import, an unpair — because from then on the
    /// engine's own state is no longer the truth about this pump. An offline
    /// pair is the opposite case: the engine is what moved the store, and it
    /// installed, erased or kept its session as part of the same command. So
    /// after one, the engine is the authority again and the latch has to go,
    /// or a stale `.paired` from an earlier import would hide a pump that has
    /// just rejected a key.
    func releasePairingLatch() {
        lock.withLock { storedPairing = nil }
    }

    /// A pairing was imported and confirmed. The engine that is running
    /// loaded its slots before this and will not see it; the stored session
    /// is what a relaunch finds, and it is `.paired` because `SessionImport`
    /// would have thrown otherwise.
    func confirmPairing() {
        lock.withLock {
            storedPairing = .paired
            engineState = .paired
            pairingState = .paired
        }
        updateStatus { _ in }
        publishSnapshot()
    }

    func addSnapshotContinuation(_ continuation: AsyncStream<YpsoPumpSnapshot>.Continuation) -> UUID {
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
    private func unlockedSnapshot() -> YpsoPumpSnapshot {
        YpsoPumpSnapshot(
            engineState: engineState,
            status: lastPumpStatus,
            lastCommunication: lastCommunication,
            serial: state.pumpSerial.flatMap(UInt32.init)
        )
    }
}

extension TrioPumpManager {
    /// The stored-pairing latch, read under the lock.
    ///
    /// Only a test asks: the latch is an implementation detail of "the store
    /// moved under a settled engine", and the value a screen sees is the
    /// snapshot, not this.
    var storedPairingForTesting: EngineState? { lock.withLock { storedPairing } }
}

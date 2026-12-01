import Foundation
import HealthKit
@preconcurrency import LoopKit

// The plumbing behind the `PumpManager` conformance: the lock-guarded
// snapshot LoopKit reads synchronously, the `Task` hop onto the actor, and
// the translation of engine events into delegate callbacks.

/// A completion handler on its way onto an actor.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Resumes at most once, whatever the delegate does with the callback it was
/// given.
final class ContinuationBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func resume(_ value: Value) {
        let pending: CheckedContinuation<Value, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(returning: value)
    }
}

extension TrioPumpManager {
    /// Everything a command needs to know, read once, under one lock.
    struct Snapshot {
        let state: TrioPumpManagerState
        let status: PumpManagerStatus
        let pairing: PumpPairingState
        let capability: DeliveryCapability
        let limits: Limits?
    }

    var hostSession: PumpHostSession { session }

    func currentSnapshot() -> Snapshot {
        lock.withLock {
            Snapshot(
                state: state,
                status: cachedStatus,
                pairing: pairingState,
                capability: capability,
                limits: limits
            )
        }
    }

    /// The two checks every command makes before anything is sent: does this
    /// build have the command, and is there a pairing?
    func preflight(
        _ kind: CommandKind,
        completion: @escaping (PumpManagerError?) -> Void
    ) -> Snapshot? {
        let snapshot = currentSnapshot()
        if let reason = snapshot.capability.refusalReason(for: kind) {
            finish(.notSubmitted(reason), completion: completion)
            return nil
        }
        guard snapshot.pairing.isPaired else {
            finish(.notSubmitted(.notPaired), completion: completion)
            return nil
        }
        return snapshot
    }

    /// Submit a command and answer the caller when the engine has settled.
    func run(
        _ command: Command,
        automatic _: Bool,
        completion: @escaping @Sendable (CommandResult) -> Void
    ) {
        let session = session
        Task { [weak self] in
            // CoreBluetooth will not connect to a peripheral it has not seen,
            // and each launch builds a new transport.
            await self?.bindPumpAddress()
            let outcome = await session.submit(command)
            guard let self else { return }
            self.applyOutcome(events: outcome.events)
            self.record(outcome.result)
            self.complete { completion(outcome.result) }
        }
    }

    func runDelivering(
        _ command: Command,
        dose: TrioPumpManagerState.CommandedDose,
        completion: @escaping @Sendable (CommandResult) -> Void
    ) {
        let session = session
        Task { [weak self] in
            guard let self else { return }
            await self.bindPumpAddress()
            await self.register(commanded: dose)
            let outcome = await session.submit(command)
            self.applyOutcome(events: outcome.events)
            // A stop that reported what was delivered has already accounted
            // for this dose, so a command that then reported nothing of its
            // own is not an uncertain delivery.
            if !outcome.result.isDeliveryUncertain || self.isInFlight(dose) {
                self.record(outcome.result)
            }
            await self.settleInFlightDose(dose, result: outcome.result)
            self.complete { completion(outcome.result) }
        }
    }

    /// End a command that was never submitted, or was refused before the
    /// radio was touched.
    func finish(_ result: CommandResult, completion: @escaping (PumpManagerError?) -> Void) {
        record(result)
        let completion = UncheckedSendable(completion)
        let error = result.pumpManagerError
        complete { completion.value(error) }
        if let error {
            report(error: error)
        }
    }

    /// The `Outcome.unknown` latch.
    func record(_ result: CommandResult) {
        guard result.isDeliveryUncertain else { return }
        // A delivery the user stopped is not an interrupted one.
        guard !lock.withLock({ isCancelling }) else { return }
        store { $0.deliveryIsUncertain = true }
        updateStatus { $0.deliveryIsUncertain = true }
        report(error: .uncertainDelivery)
    }

    func complete(_ block: @escaping @Sendable () -> Void) {
        delegateQueue.async(execute: block)
    }

    func report(error: PumpManagerError) {
        complete { [weak self] in
            guard let self else { return }
            self.delegate?.pumpManager(self, didError: error)
        }
    }

    // MARK: - Mutating stored state

    func onDeliveryStarted(_ body: @escaping @Sendable () -> Void) {
        lock.withLock { deliveryStartedHook = body }
    }

    func clearDeliveryStartedHook() {
        lock.withLock { deliveryStartedHook = nil }
    }

    private func noteDeliveryStarted() {
        let hook = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { deliveryStartedHook = nil }
            return deliveryStartedHook
        }
        hook?()
    }

    func store(_ mutate: (inout TrioPumpManagerState) -> Void) {
        lock.withLock { mutate(&state) }
        complete { [weak self] in
            guard let self else { return }
            self.delegate?.pumpManagerDidUpdateState(self)
        }
    }

    func store(basalProfile: [BasalSegment]) {
        store { $0.basalProfile = basalProfile }
    }

    /// Mutate the cached status and tell everyone who asked, if it changed.
    func updateStatus(_ mutate: (inout PumpManagerStatus) -> Void) {
        let (old, new, observers) = lock.withLock { () -> (PumpManagerStatus, PumpManagerStatus, [StatusObserver]) in
            let old = cachedStatus
            var updated = cachedStatus
            mutate(&updated)
            cachedStatus = updated
            statusObservers.removeAll { $0.observer == nil }
            return (old, updated, statusObservers)
        }
        guard old != new else { return }

        let payload = UncheckedSendable((old: old, new: new, observers: observers))
        complete { [weak self] in
            guard let self else { return }
            self.delegate?.pumpManager(self, didUpdate: payload.value.new, oldStatus: payload.value.old)
        }
        for entry in observers {
            let entryBox = UncheckedSendable(entry)
            entry.queue.async { [weak self] in
                guard let self else { return }
                entryBox.value.observer?.pumpManager(self, didUpdate: payload.value.new, oldStatus: payload.value.old)
            }
        }
    }

    func setBolusState(_ bolusState: PumpManagerStatus.BolusState) {
        updateStatus { $0.bolusState = bolusState }
    }

    func setBasalDeliveryState(_ basalDeliveryState: PumpManagerStatus.BasalDeliveryState) {
        updateStatus { $0.basalDeliveryState = basalDeliveryState }
    }

    // MARK: - Engine events

    func handle(events: [Event]) {
        apply(events: events)
    }

    /// Apply what a finished command reported, without replaying the progress
    /// it already published while it ran.
    func applyOutcome(events: [Event]) {
        apply(events: events.filter {
            if case .progress = $0 { return false }
            return true
        })
    }

    func apply(events: [Event]) {
        guard !events.isEmpty else { return }
        // The engine only produces events when the pump has said something,
        // so this is the one place "it answered" is known.
        noteCommunication()
        for event in events {
            switch event {
            case let .deviceInfo(info):
                apply(deviceInfo: info)
            case let .stateChanged(engineState):
                applyEngineState(engineState)
            case let .therapyChanged(therapy):
                apply(therapy: therapy)
            case let .progress(_, delivered, requested):
                apply(progressDelivered: delivered, requested: requested)
                // The pump is delivering.
                noteDeliveryStarted()
            case let .log(level, line):
                log(level: level, line: line)
            case .finished,
                 .started,
                 .unrecognized:
                // `finished` is consumed by the command that submitted it;
                // `started` and `unrecognized` carry nothing a status needs.
                break
            }
        }
        publishSnapshot()
    }

    func apply(deviceInfo info: DeviceInfo) {
        lock.withLock {
            limits = info.limits
            capabilities = info.capabilities
            state.pumpSerial = info.serial
            state.pumpFirmware = info.firmware
            state.variantId = info.variant
            if let capacity = info.capabilities.reservoirCapacityMilliunits {
                state.reservoirCapacityMilliunits = capacity
            }
        }
        // Which revision of each service this pump runs.
        Self.hostLog(
            "published basal grid: "
                + supportedBasalRates.prefix(4).map { "\($0)" }.joined(separator: ", ")
                + " … \(supportedBasalRates.last.map { "\($0)" } ?? "-"), "
                + "\(supportedBasalRates.count) rates; bolus from "
                + "\(supportedBolusVolumes.first.map { "\($0)" } ?? "-")"
        )
        if !info.versions.isEmpty {
            Self.hostLog(
                "pump services: " + info.versions.map { "\($0.service) \($0.version)" }.joined(separator: ", ")
            )
        }
        complete { [weak self] in
            guard let self else { return }
            self.delegate?.pumpManagerDidUpdateState(self)
        }
    }

    func apply(therapy: TherapyState) {
        let snapshot = currentSnapshot()
        let now = Date()
        let basal = basalDeliveryState(from: therapy, snapshot: snapshot, at: now)
        let bolus = bolusState(from: therapy, at: now)
        updateStatus {
            $0.basalDeliveryState = basal
            $0.bolusState = bolus
        }
    }

    func apply(pumpStatus: PumpStatus) {
        // The status the pump reported, kept as reported: the settings screen
        // renders this, and `cachedStatus` below is LoopKit's translation of
        // it rather than a second copy of it.
        lock.withLock {
            lastPumpStatus = pumpStatus
            lastCommunication = Date()
        }
        defer { publishSnapshot() }

        // Battery is whole percent on the ABI and 0...1 in LoopKit.
        let battery = pumpStatus.batteryPercent.map { Double($0) / 100.0 }
        if let reservoir = pumpStatus.reservoirMilliunits {
            report(reservoirMilliunits: reservoir, at: Date())
        }
        logIfChanged(pumpBasal: pumpStatus.basalMilliunitsPerHour)
        apply(therapy: pumpStatus.therapy)
        updateStatus {
            $0.pumpBatteryChargeRemaining = battery
            // The engine is the authority on whether delivery is still
            // uncertain.
            $0.deliveryIsUncertain = pumpStatus.deliveryUncertain
        }
        store { $0.deliveryIsUncertain = pumpStatus.deliveryUncertain }
    }

    /// Record the pump's own basal rate next to the one Trio schedules.
    private func logIfChanged(pumpBasal reported: UInt32?) {
        let (changed, profile, timeZone) = lock.withLock { () -> (Bool, [BasalSegment], TimeZone) in
            let changed = loggedPumpBasalMilliunitsPerHour != .some(reported)
            if changed { loggedPumpBasalMilliunitsPerHour = .some(reported) }
            return (changed, state.basalProfile, state.timeZone)
        }
        guard changed else { return }
        let scheduled = TempBasalResolution.scheduledMilliunitsPerHour(
            profile: profile, at: Date(), timeZone: timeZone
        )
        Self.hostLog(
            "pump basal rate \(reported.map { "\($0) mU/h" } ?? "not reported"), "
                + "Trio schedules \(scheduled.map { "\($0) mU/h" } ?? "nothing") right now"
        )
    }

    private func totalMilliunits(reported: UInt32) -> UInt32 {
        guard reported == 0 else { return reported }
        return lock.withLock { state.inFlightDose?.requestedMilliunits } ?? 0
    }

    func apply(progressDelivered delivered: UInt32, requested rawRequested: UInt32) {
        let now = Date()
        let requested = totalMilliunits(reported: rawRequested)
        noteInFlight(deliveredMilliunits: delivered)
        let dose = DoseEntry(
            type: .bolus,
            startDate: now,
            endDate: now,
            value: TrioInsulin.loopKitUnits(milliunits: requested),
            unit: .units,
            decisionId: nil,
            deliveredUnits: TrioInsulin.loopKitUnits(milliunits: delivered),
            isMutable: true
        )
        setBolusState(.inProgress(dose))
        let reporter = lock.withLock { progressReporter }
        reporter?.update(
            deliveredUnits: TrioInsulin.loopKitUnits(milliunits: delivered),
            percentComplete: requested == 0 ? 0 : Double(delivered) / Double(requested)
        )
    }

    private func basalDeliveryState(
        from therapy: TherapyState,
        snapshot: Snapshot,
        at now: Date
    ) -> PumpManagerStatus.BasalDeliveryState? {
        switch therapy.mode {
        case .off,
             .suspended:
            return .suspended(now)
        case .unknown,
             .unrecognized:
            return nil
        case .running:
            switch therapy.basal {
            case .scheduled:
                return .active(now)
            case let .temporary(rate, seconds):
                // Trio stores absolute rates, so a percentage has to be
                // resolved against the active profile before it is reported.
                guard let milliunitsPerHour = TempBasalResolution.absoluteMilliunitsPerHour(
                    rate,
                    profile: snapshot.state.basalProfile,
                    at: now,
                    timeZone: snapshot.state.timeZone
                ) else {
                    // No profile to resolve against: say a temp basal is
                    // running without inventing its rate.
                    return .active(now)
                }
                let dose = DoseEntry(
                    type: .tempBasal,
                    startDate: now,
                    endDate: now.addingTimeInterval(TimeInterval(seconds)),
                    value: TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour: milliunitsPerHour),
                    unit: .unitsPerHour,
                    decisionId: nil,
                    isMutable: true
                )
                return .tempBasal(dose)
            case .unknown,
                 .unrecognized:
                // The mode is the authority on whether insulin is being
                // delivered, and it says running.
                return .active(now)
            }
        }
    }

    private func bolusState(from therapy: TherapyState, at now: Date) -> PumpManagerStatus.BolusState {
        switch therapy.bolus {
        case let .immediate(reportedMilliunits, deliveredMilliunits):
            // A bolus status that has cleared decodes as an immediate bolus
            // of nothing.
            guard reportedMilliunits > 0 || deliveredMilliunits > 0 else { return .noBolus }
            let requestedMilliunits = totalMilliunits(reported: reportedMilliunits)
            let dose = DoseEntry(
                type: .bolus,
                startDate: now,
                endDate: now,
                value: TrioInsulin.loopKitUnits(milliunits: requestedMilliunits),
                unit: .units,
                decisionId: nil,
                deliveredUnits: TrioInsulin.loopKitUnits(milliunits: deliveredMilliunits),
                isMutable: true
            )
            return .inProgress(dose)
        case .idle,
             .unknown,
             .unrecognized:
            return .noBolus
        }
    }

    // MARK: - Delegate traffic

    func report(reservoirMilliunits: UInt32, at date: Date) {
        let units = TrioInsulin.loopKitUnits(milliunits: reservoirMilliunits)
        complete { [weak self] in
            guard let self else { return }
            self.delegate?.pumpManager(self, didReadReservoirValue: units, at: date) { _ in }
        }
    }

    func log(level: UInt8, line: String) {
        let type: DeviceLogEntryType = level >= 3 ? .error : .delegate
        let identifier = lock.withLock { state.pumpSerial }
        complete { [weak self] in
            guard let self else { return }
            self.delegate?.deviceManager(
                self,
                logEventForDeviceIdentifier: identifier,
                type: type,
                message: line,
                completion: nil
            )
        }
    }

}

/// A dose progress reporter fed by `Event.progress`.
final class TrioDoseProgressReporter: DoseProgressReporter, @unchecked Sendable {
    private let lock = NSLock()
    private let queue: DispatchQueue
    private var observers: [WeakObserver] = []
    private var current = DoseProgress(deliveredUnits: 0, percentComplete: 0)

    private struct WeakObserver {
        weak var observer: DoseProgressObserver?
    }

    init(queue: DispatchQueue) { self.queue = queue }

    var progress: DoseProgress { lock.withLock { current } }

    func addObserver(_ observer: DoseProgressObserver) {
        lock.withLock {
            observers.removeAll { $0.observer == nil }
            observers.append(WeakObserver(observer: observer))
        }
    }

    func removeObserver(_ observer: DoseProgressObserver) {
        lock.withLock { observers.removeAll { $0.observer === observer || $0.observer == nil } }
    }

    func update(deliveredUnits: Double, percentComplete: Double) {
        let observers: [WeakObserver] = lock.withLock {
            current = DoseProgress(deliveredUnits: deliveredUnits, percentComplete: percentComplete)
            self.observers.removeAll { $0.observer == nil }
            return self.observers
        }
        let payload = UncheckedSendable(observers)
        queue.async { [weak self] in
            guard let self else { return }
            for entry in payload.value { entry.observer?.doseProgressReporterDidUpdate(self) }
        }
    }
}

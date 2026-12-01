import Foundation
import PumpHostKit

/// One submitted command and everything that came back with it.
public struct CommandRun: Sendable {
    /// The engine's id for the command, or nil when nothing was submitted.
    public let id: UInt32?
    public let result: CommandResult
    /// Every event the engine produced while the command ran, in order.
    public let events: [Event]
}

/// The bridge between LoopKit's largely synchronous `PumpManager` protocol and
/// the actor that owns the engine.
///
/// ## Why this type exists
///
/// `PumpHost` is an actor, and the engine underneath it must be driven from
/// one serial executor for its whole life (guideline 04, rule E1 — the engine
/// is not `Sync`, and `EngineHandle`'s internal mutex is a seat belt, not
/// permission). LoopKit asks for the opposite shape: properties read
/// synchronously from any thread, and methods that take a completion handler
/// and must not block the caller.
///
/// Three things are needed and they are deliberately separated:
///
/// 1. **One executor.** The engine is reached only through `PumpHost`, which
///    is an actor, so every call into it already arrives on that actor.
/// 2. **One command at a time, in order.** Actor isolation alone does *not*
///    give this: `PumpHost.submit` suspends while it drains actions, and Swift
///    actors are reentrant, so a second `submit` would interleave with the
///    first across that suspension. The FIFO gate below is what makes a
///    command's submit-run-settle sequence atomic with respect to other
///    commands. It is an async gate, not a lock: nothing blocks a thread.
/// 3. **Nothing synchronous.** No `PumpManager` method waits on this actor.
///    Each one hands a job to it and returns; the completion handler is called
///    later, on `delegateQueue`. State LoopKit reads synchronously —
///    `status`, `lastSync`, `supportedBolusVolumes` — is a lock-guarded
///    snapshot in `TrioPumpManager`, updated *from* this actor, never read
///    *through* it. That is the whole of the bridge: commands flow in
///    asynchronously, state flows out as a snapshot.
///
/// The one path that must not queue is `emergencyStop()`: `Engine::stop()` is
/// never refused and never queued behind anything else, so it bypasses the
/// gate. A stop that waits for the bolus it is cancelling would be useless.
public actor PumpHostSession {
    public let driverInfo: DriverInfo
    public let capability: DeliveryCapability

    private let host: PumpHost
    /// The transport the host runs on, when this session built its own.
    ///
    /// The app needs it to bind the driver's address to a scanned peripheral;
    /// a session handed services by a test has nothing to offer here.
    public var bluetooth: CoreBluetoothTransport? { services?.ble as? CoreBluetoothTransport }

    /// The services the host runs against, when this session built them.
    ///
    /// The engine is never reached through these — it is reached through
    /// `host`, and only through `host`. They are here for the one operation
    /// that is about the *store* rather than about the engine: erasing
    /// `Slot.session` when a pairing is removed.
    private let services: HostServices?
    private var observer: (@Sendable ([Event]) -> Void)?

    /// Every event drained from the host, in order.
    ///
    /// Session-level, not per command, because `emergencyStop` runs *beside*
    /// whatever is delivering — that is the whole point of it. A per-command
    /// buffer let one command's drain swallow the other's `finished` event,
    /// and a stop that cannot find its own outcome reports a failure for a
    /// cancellation that worked. Each command reads the window that opened
    /// when it started, and picks out its own id.
    private var seen: [Event] = []
    /// How many commands are running. The log is only trimmed at rest, so a
    /// window cannot be cut from under a command still reading it.
    private var running = 0

    // The FIFO gate. `busy` is held for the whole of one command.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(driverInfo: DriverInfo, host: PumpHost, services: HostServices? = nil) {
        self.driverInfo = driverInfo
        self.host = host
        self.services = services
        capability = DeliveryCapability(driverInfo: driverInfo)
    }

    public init(
        driverInfo: DriverInfo,
        engine: any PumpEngine,
        services: HostServices,
        resendable: Set<Uuid> = []
    ) {
        self.init(
            driverInfo: driverInfo,
            host: PumpHost(driverInfo: driverInfo, engine: engine, services: services, resendable: resendable),
            services: services
        )
    }

    /// Erase `Slot.session`: the whole of a pairing, and nothing else.
    ///
    /// The monotonic slots are deliberately left alone — see
    /// `TrioPumpManager.unpair()`. Nothing is read back and nothing is
    /// logged: the one thing this touches must never be rendered.
    ///
    /// - Throws: `TrioPumpAdapterError.driverNotLinked` when this session was
    ///   built around a host whose services it was not given, which is a
    ///   programming error rather than a state a user can reach.
    public func eraseSessionSlot() async throws {
        guard let services else { throw TrioPumpAdapterError.driverNotLinked }
        try await services.store.erase(slot: .session)
    }

    /// Whether `Slot.session` holds anything at all.
    ///
    /// A yes/no over the one slot that must never be rendered: the bytes are
    /// loaded, counted as present or absent, and dropped. Nothing is
    /// unwrapped, nothing is parsed and nothing is logged.
    ///
    /// It is asked because `Command.pair` needs what the stored record
    /// carries — the pump's serial and the authorization password it demands
    /// before it will offer its key — and the engine answers
    /// `Refusal.notPaired` when there is none. Asking first turns that into a
    /// sentence on a screen instead of a round trip.
    ///
    /// - Returns: nil when this session was built without services, which is
    ///   "cannot tell" rather than "no".
    public func hasStoredSession() async -> Bool? {
        guard let services else { return nil }
        do {
            // A store that threw is not a store that answered "nothing": the
            // two are kept apart, because only one of them is safe to pair on.
            return (try await services.store.load(slot: .session)?.isEmpty == false)
        } catch {
            return nil
        }
    }

    /// Called with every batch of engine events, on this actor.
    public func setEventObserver(_ observer: @escaping @Sendable ([Event]) -> Void) {
        self.observer = observer
    }

    /// Start forwarding peripheral notifications, and drain whatever the
    /// engine has already said (it reaches `Paired` or `Unpaired` on its own,
    /// from stored state, before any command).
    public func start() async {
        await host.start()
        try? await host.run()
        await publishNewEvents()
    }

    public func stop() async {
        await host.stopForwarding()
    }

    public func currentEngineState() async -> EngineState {
        await host.engineState
    }

    public func currentPairingState() async -> PumpPairingState {
        PumpPairingState(engineState: await host.engineState)
    }

    public func currentTherapyState() async -> TherapyState {
        await host.therapyState
    }

    public func currentViolations() async -> [Violation] {
        await host.violations
    }

    /// The last few actions the engine asked for, as the host recorded them.
    /// Redacted by construction: UUIDs and byte counts, never payloads.
    public func transcriptTail(_ count: Int = 8) async -> [String] {
        Array(await host.transcript.suffix(count))
    }

    // MARK: - Submitting

    /// Submit one command and wait for the engine to settle.
    ///
    /// Never retries. Not on a timeout, not on a disconnect, not on an
    /// `Outcome.unknown`. Retrying is a decision for a human looking at
    /// reconciled history, and this adapter does not take it.
    public func submit(_ command: Command) async -> CommandRun {
        await acquire()
        defer { release() }
        return await perform(command)
    }

    /// Pair this pump: agree a new key with it under the server key `serverKey`
    /// names, and store the session that comes out.
    ///
    /// It goes through `submit`, which means through the same FIFO gate as
    /// every other command. There is no second path to the engine and there
    /// will not be one: the engine is not reentrant, and an offline pair
    /// reconnects, re-keys and rewrites `Slot.session` underneath anything
    /// else that happened to be in flight.
    ///
    /// - Parameters:
    ///   - address: the pump's BLE address, as the scan reported it. The
    ///     engine connects to it directly — there is no identify step before
    ///     the key, because the serial characteristic is sealed.
    ///   - serverKey: the `KeyRef` naming the host-held private key to agree
    ///     against: `ServerKeyImport.keyRef(forSerial:)`, which is
    ///     `server.<serial>`. **Never nil in practice.** The engine refuses
    ///     `notPaired` for nil, but a name that points at nothing is worse
    ///     than nil: the keystore mints an agreement key on first use, so
    ///     pairing against an unfiled ref would key the pump to a secret
    ///     nobody holds. The caller checks that the key exists first; see
    ///     `TrioPumpManager.pairingReadiness()`.
    public func pair(address: Data, serverKey: String?) async -> CommandRun {
        await submit(.pair(address: address, serverKey: serverKey))
    }

    /// `Engine::stop()`: bring delivery back to a known-safe state.
    ///
    /// Bypasses the gate on purpose — rule E4 says stop is always accepted and
    /// never queued. It is the one call that may interleave with a running
    /// command, and the engine is written to expect exactly that.
    public func emergencyStop() async -> CommandRun {
        let window = openWindow()
        var id: UInt32?
        var thrown: Error?
        do { id = try await host.emergencyStop() } catch { thrown = error }

        // The stop may have been left for a running loop to drain, so its
        // outcome arrives on that loop's schedule, not on this call's. Wait
        // for it rather than declare a failure the moment it is not there.
        if thrown == nil, let id {
            for _ in 0 ..< 150 {
                await drainOnce()
                if outcome(for: id, in: Array(seen[min(window, seen.count)...])) != nil { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        await drainOnce()
        let events = closeWindow(from: window)

        if let thrown {
            return CommandRun(id: id, result: violationResult(thrown, mustNotRepeat: false), events: events)
        }
        guard let id, let outcome = outcome(for: id, in: events) else {
            // A stop that did not report is not an uncertain *delivery*: it
            // can only reduce delivery. Report it as a failure so the caller
            // can stop again.
            return CommandRun(id: id, result: .failed(.host), events: events)
        }
        return CommandRun(id: id, result: CommandResult(outcome: outcome), events: events)
    }

    /// Let host time reach `deadline`, firing engine timeouts on the way.
    public func advance(to deadline: MonotonicTime) async {
        try? await host.advance(to: deadline)
        await publishNewEvents()
    }

    public func noteLinkLost() async {
        try? await host.noteLinkLost()
        await publishNewEvents()
    }

    /// How far the command in flight has got. Nil when nothing is running.
    public func progress() async -> PumpHost.Progress? {
        await host.progress
    }

    public func noteWallClock() async {
        try? await host.noteWallClock()
        await publishNewEvents()
    }

    // MARK: - One command

    private func perform(_ command: Command) async -> CommandRun {
        guard let kind = command.kind else {
            return CommandRun(id: nil, result: .notSubmitted(.unsupported(.unrecognized)), events: [])
        }

        // `Command.pair` delivers no insulin, so `deliversInsulin` is false
        // for it — and it is still the one other command that must never be
        // silently sent twice. An offline pair rewrites the pump's key, resets
        // its counters and bumps its reboot epoch; an answer that never
        // arrived may mean all of that already happened. Repeating it would
        // re-key a pump that is already keyed, against a counter that has
        // moved. So it is held to the delivery rule: an attempt that did not
        // report is `uncertain`, never `failed`, because a caller is free to
        // retry a failure.
        let mustNotRepeat = command.deliversInsulin || kind == .pair

        // 1. This build. Checked here rather than in `PumpHost`, which would
        //    record a `Violation` — and a build without a feature is not a
        //    driver bug.
        if let reason = capability.refusalReason(for: kind) {
            return CommandRun(id: nil, result: .notSubmitted(reason), events: [])
        }

        // 2. The engine's own opinion, which costs nothing and sends nothing.
        //    A refusal here means the command never left the phone.
        do {
            if let refusal = try await host.refusal(for: command) {
                return CommandRun(id: nil, result: .refused(refusal), events: await takeAndPublish())
            }
        } catch {
            return CommandRun(id: nil, result: .refused(.unsupported), events: await takeAndPublish())
        }

        // 3. Submit, and run until the engine settles.
        //
        // A delivering command runs for as long as the pump delivers, so the
        // events it produces on the way — the progress of a bolus above all —
        // are useless if they only arrive at the end. They are drained and
        // published while the command is still running, into a buffer that is
        // also what the outcome is read from afterwards: an event is taken
        // from the host exactly once and is never both streamed and counted
        // again.
        let window = openWindow()
        let drain = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 150_000_000)
                await self.drainOnce()
            }
        }

        var id: UInt32?
        var thrown: Error?
        do { id = try await host.submit(command) } catch { thrown = error }
        drain.cancel()
        await drainOnce()
        let events = closeWindow(from: window)

        if let thrown {
            return CommandRun(
                id: id,
                result: violationResult(thrown, mustNotRepeat: mustNotRepeat),
                events: events
            )
        }

        guard let id else {
            return CommandRun(id: nil, result: .failed(.host), events: events)
        }
        guard let outcome = outcome(for: id, in: events) else {
            // The engine settled without finishing the command. For anything
            // that delivers insulin — and for a pairing, see above — that is
            // "we do not know", never "it failed": a caller is free to retry
            // a failure.
            return CommandRun(
                id: id,
                result: mustNotRepeat ? .uncertain : .failed(.host),
                events: events
            )
        }
        return CommandRun(id: id, result: CommandResult(outcome: outcome), events: events)
    }

    /// A host `Violation` thrown out of `submit`.
    ///
    /// `unsupportedCommand` is thrown *before* the engine is handed anything,
    /// so nothing was sent. Every other violation is thrown while the command
    /// was in flight, so a delivering command may have reached the pump.
    private func violationResult(_ error: Error, mustNotRepeat: Bool) -> CommandResult {
        if let violation = error as? Violation {
            if case let .unsupportedCommand(kind) = violation {
                return .notSubmitted(capability.refusalReason(for: kind) ?? .unsupported(kind))
            }
            return mustNotRepeat ? .uncertain : .notSubmitted(.hostViolation(violation.description))
        }
        return mustNotRepeat ? .uncertain : .failed(.host)
    }

    private func outcome(for id: UInt32, in events: [Event]) -> Outcome? {
        for event in events.reversed() {
            if case let .finished(finishedId, outcome) = event, finishedId == id { return outcome }
        }
        return nil
    }

    // MARK: - Events

    /// Take everything the engine has reported since the last call.
    ///
    /// `PumpHost.drainEvents()` returns the buffer and clears it, so this is
    /// O(the events that just happened) rather than O(every event ever
    /// produced). It also drains the engine first, which is what lets a
    /// snapshot pick up events produced with no command in flight.
    ///
    /// It is the only reader: anything else draining the same host would take
    /// events this session then never sees.
    private func takeNewEvents() async -> [Event] {
        await host.drainEvents()
    }

    /// Where this command's window starts in `seen`.
    private func openWindow() -> Int {
        running += 1
        return seen.count
    }

    /// Everything reported since the window opened. A stop that ran beside a
    /// delivery sees the delivery's events too, which is what lets it read
    /// what came out before it stopped.
    private func closeWindow(from start: Int) -> [Event] {
        running = max(0, running - 1)
        let events = start < seen.count ? Array(seen[start...]) : []
        if running == 0, seen.count > 500 { seen.removeAll() }
        return events
    }

    /// Take what the host has, record it, and publish it as it happens.
    private func drainOnce() async {
        let batch = await host.drainEvents()
        guard !batch.isEmpty else { return }
        seen.append(contentsOf: batch)
        publish(batch)
    }

    @discardableResult private func takeAndPublish() async -> [Event] {
        let events = await takeNewEvents()
        publish(events)
        return events
    }

    private func publishNewEvents() async {
        await takeAndPublish()
    }

    private func publish(_ events: [Event]) {
        guard !events.isEmpty, let observer else { return }
        observer(events)
    }

    // MARK: - The FIFO gate

    /// An async gate, in arrival order. No thread is ever blocked: a caller
    /// that finds the session busy suspends until the command ahead of it has
    /// settled.
    private func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // `busy` stays true: it passes straight to the next waiter, so no
            // command submitted later can overtake one already queued.
            waiters.removeFirst().resume()
        }
    }
}

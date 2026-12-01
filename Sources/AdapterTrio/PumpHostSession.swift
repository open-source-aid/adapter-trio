import Foundation

/// One submitted command and everything that came back with it.
public struct CommandRun: Sendable {
    /// The engine's id for the command, or nil when nothing was submitted.
    public let id: UInt32?
    public let result: CommandResult
    /// Every event the engine produced while the command ran, in order.
    public let events: [Event]
}

/// The bridge between LoopKit's largely synchronous `PumpManager` protocol
/// and the actor that owns the engine.
public actor PumpHostSession {
    public let driverInfo: DriverInfo
    public let capability: DeliveryCapability

    private let host: PumpHost
    /// The transport the host runs on, when this session built its own.
    public var bluetooth: CoreBluetoothTransport? { services?.ble as? CoreBluetoothTransport }

    /// The services the host runs against, when this session built them.
    private let services: HostServices?
    private var observer: (@Sendable ([Event]) -> Void)?

    /// Every event drained from the host, in order.
    private var seen: [Event] = []
    /// How many commands are running.
    private var running = 0

    // The FIFO gate.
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
    public func eraseSessionSlot() async throws {
        guard let services else { throw TrioPumpAdapterError.driverNotLinked }
        try await services.store.erase(slot: .session)
    }

    /// Whether `Slot.session` holds anything at all.
    public func hasStoredSession() async -> Bool? {
        guard let services else { return nil }
        do {
            // A store that threw is not a store that answered "nothing": the
            // two are kept apart, because only one of them is safe to pair
            // on.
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
    public func transcriptTail(_ count: Int = 8) async -> [String] {
        Array(await host.transcript.suffix(count))
    }

    // MARK: - Submitting

    /// Submit one command and wait for the engine to settle.
    public func submit(_ command: Command) async -> CommandRun {
        await acquire()
        defer { release() }
        return await perform(command)
    }

    /// Pair this pump: agree a new key with it under the server key
    /// `serverKey` names, and store the session that comes out.
    public func pair(address: Data, serverKey: String?) async -> CommandRun {
        await submit(.pair(address: address, serverKey: serverKey))
    }

    /// `Engine::stop()`: bring delivery back to a known-safe state.
    public func emergencyStop() async -> CommandRun {
        let window = openWindow()
        var id: UInt32?
        var thrown: Error?
        do { id = try await host.emergencyStop() } catch { thrown = error }

        // The stop may have been left for a running loop to drain, so its
        // outcome arrives on that loop's schedule, not on this call's.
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
            // can only reduce delivery.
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

    /// How far the command in flight has got.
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
        // silently sent twice. An offline pair rewrites the pump's key,
        // resets its counters and bumps its reboot epoch; an answer that
        // never arrived may mean all of that already happened. Repeating it
        // would re-key a pump that is already keyed, against a counter that
        // has moved. So it is held to the delivery rule: an attempt that did
        // not report is `uncertain`, never `failed`, because a caller is free
        // to retry a failure.
        let mustNotRepeat = command.deliversInsulin || kind == .pair

        // 1.
        if let reason = capability.refusalReason(for: kind) {
            return CommandRun(id: nil, result: .notSubmitted(reason), events: [])
        }

        // 2.
        do {
            if let refusal = try await host.refusal(for: command) {
                return CommandRun(id: nil, result: .refused(refusal), events: await takeAndPublish())
            }
        } catch {
            return CommandRun(id: nil, result: .refused(.unsupported), events: await takeAndPublish())
        }

        // 3.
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
            // The engine settled without finishing the command.
            return CommandRun(
                id: id,
                result: mustNotRepeat ? .uncertain : .failed(.host),
                events: events
            )
        }
        return CommandRun(id: id, result: CommandResult(outcome: outcome), events: events)
    }

    /// A host `Violation` thrown out of `submit`.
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
    private func takeNewEvents() async -> [Event] {
        await host.drainEvents()
    }

    /// Where this command's window starts in `seen`.
    private func openWindow() -> Int {
        running += 1
        return seen.count
    }

    /// Everything reported since the window opened.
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

    /// An async gate, in arrival order.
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

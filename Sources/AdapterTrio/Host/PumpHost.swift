import Foundation

/// Something the engine did that the host will not let through.
public enum Violation: Error, Hashable, Sendable, CustomStringConvertible {
    /// A write that timed out was sent again.
    case resentAfterTimeout(characteristic: Uuid, bytes: Int)
    /// The engine rejected a completion quoting the id it had just asked for.
    case completionRejected(String)
    /// The engine kept asking for work past the step budget.
    case neverSettled(afterSteps: Int)
    /// Touched a characteristic the driver never declared in
    /// `DriverInfo.gatt`.
    case unannouncedCharacteristic(service: Uuid, characteristic: Uuid)
    /// Subscribed to a characteristic declared without `notify` (guideline
    /// 04, rule E9).
    case undeclaredSubscription(service: Uuid, characteristic: Uuid)
    /// Asked for a storage slot the driver never declared.
    case unannouncedSlot(Slot)
    /// Issued a command the driver's own `DriverInfo` says it does not
    /// support.
    case unsupportedCommand(CommandKind)

    public var description: String {
        switch self {
        case let .resentAfterTimeout(characteristic, bytes):
            return "write of \(bytes) B to \(characteristic.uuidString) resent after a timeout"
        case let .completionRejected(error):
            return "completion rejected: \(error)"
        case let .neverSettled(steps):
            return "engine never settled after \(steps) steps"
        case let .unannouncedCharacteristic(service, characteristic):
            return "touched unannounced \(service.uuidString)/\(characteristic.uuidString)"
        case let .undeclaredSubscription(service, characteristic):
            return "subscribed to \(service.uuidString)/\(characteristic.uuidString), which is not declared with notify"
        case let .unannouncedSlot(slot):
            return "used unannounced slot \(slot)"
        case let .unsupportedCommand(kind):
            return "submitted unsupported command \(kind)"
        }
    }
}

/// Drives one engine against one set of host services.
public actor PumpHost {
    public let driverInfo: DriverInfo

    private let engine: any PumpEngine
    private let services: HostServices

    /// Characteristics whose writes are safe to repeat after a timeout — pure
    /// reads, status polls.
    private let resendable: Set<Uuid>

    /// Upper bound on actions per drain, so a looping engine fails loudly.
    private let stepBudget: Int

    /// How far the command in flight has got, as a count of actions performed
    /// since it was submitted, and when it started.
    public struct Progress: Sendable, Equatable {
        public let startedAt: Date
        public let steps: Int
    }

    public private(set) var progress: Progress?

    public private(set) var transcript: [String] = []
    public private(set) var violations: [Violation] = []
    /// Events the engine has reported and nobody has taken yet.
    public private(set) var events: [Event] = []

    private var pendingNotifications: [PumpNotification] = []
    private var timedOutWrite: (characteristic: Uuid, data: Data)?
    private var notificationTask: Task<Void, Never>?

    public init(
        driverInfo: DriverInfo,
        engine: any PumpEngine,
        services: HostServices,
        resendable: Set<Uuid> = [],
        stepBudget: Int = 100_000
    ) {
        self.driverInfo = driverInfo
        self.engine = engine
        self.services = services
        self.resendable = resendable
        self.stepBudget = stepBudget
    }

    deinit { notificationTask?.cancel() }

    /// Start forwarding peripheral notifications into the engine.
    public func start() {
        guard notificationTask == nil else { return }
        let stream = services.ble.notifications
        notificationTask = Task { [weak self] in
            for await notification in stream {
                await self?.enqueue(notification)
            }
        }
    }

    public func stopForwarding() {
        notificationTask?.cancel()
        notificationTask = nil
    }

    private func enqueue(_ notification: PumpNotification) {
        pendingNotifications.append(notification)
    }

    // MARK: - Driving the engine

    /// Submit a command and run until the engine settles.
    @discardableResult
    public func submit(_ command: Command) async throws -> UInt32 {
        // A build with `delivery` off cannot be handed a bolus.
        guard let kind = command.kind, driverInfo.supports(kind) else {
            let violation = Violation.unsupportedCommand(command.kind ?? .unrecognized)
            violations.append(violation)
            throw violation
        }
        // Time is the host's to supply, and a driver that has never been
        // given any falls back to whatever it must.
        engine.handleWallClock(unixMillis: services.clock.wallClock.unixMilliseconds)
        let id = try engine.submit(command: command)
        progress = Progress(startedAt: services.clock.wallClock.date, steps: 0)
        defer { progress = nil }
        try await runHonouringTimeouts()
        return id
    }

    /// Run, and keep running across the waits the engine asks for.
    private func runHonouringTimeouts() async throws {
        while true {
            try await run()
            guard let at = engine.pollTimeout() else { return }
            note("waiting for the engine's own deadline")
            await services.clock.sleep(until: MonotonicTime(milliseconds: at))
            engine.handleTimeout(nowMillis: at)
        }
    }

    /// Bring delivery back to a safe state.
    @discardableResult
    public func emergencyStop() async throws -> UInt32 {
        let id = engine.stop()
        note("stop submitted")
        if !isRunning { try await runHonouringTimeouts() }
        return id
    }

    /// Whether an action loop is draining the engine right now.
    public private(set) var isRunning = false

    /// Drain actions until the engine has nothing left to ask for.
    public func run() async throws {
        isRunning = true
        defer { isRunning = false }
        for _ in 0 ..< stepBudget {
            deliverNotifications()
            collectEvents()

            guard let action = engine.pollAction() else {
                collectEvents()
                note("idle: the engine asked for nothing more")
                return
            }
            if let current = progress {
                progress = Progress(startedAt: current.startedAt, steps: current.steps + 1)
            }
            note(action.transcriptLine)

            if let violation = check(action) {
                violations.append(violation)
                note("op#\(action.id) refused by the host: \(violation)")
                throw violation
            }

            let completion = await perform(action)
            note("op#\(action.id) -> \(completion.transcriptLine)")
            do {
                try engine.handleCompletion(id: action.id, completion: completion)
            } catch {
                let violation = Violation.completionRejected(String(describing: error))
                violations.append(violation)
                throw violation
            }
        }
        let violation = Violation.neverSettled(afterSteps: stepBudget)
        violations.append(violation)
        note("\(violation)")
        throw violation
    }

    /// Append to the transcript and hand the line to the app's log.
    private func note(_ line: String) {
        transcript.append(line)
        if transcript.count > 400 { transcript.removeFirst(transcript.count - 400) }
        services.log(line)
    }

    /// Let host time reach `deadline`, firing engine timeouts on the way, and
    /// run after each one.
    public func advance(to deadline: MonotonicTime) async throws {
        while true {
            try await run()
            guard let at = engine.pollTimeout(), at <= deadline.milliseconds else { return }
            engine.handleTimeout(nowMillis: at)
        }
    }

    public func noteWallClock() async throws {
        engine.handleWallClock(unixMillis: services.clock.wallClock.unixMilliseconds)
        try await run()
    }

    public func noteLinkLost() async throws {
        timedOutWrite = nil
        engine.handleLinkLost()
        try await run()
    }

    public var engineState: EngineState { engine.state() }
    public var therapyState: TherapyState { engine.therapy() }

    /// Why this command would be refused right now, without sending anything.
    public func refusal(for command: Command) throws -> Refusal? {
        try engine.guard(command: command)
    }

    private func deliverNotifications() {
        guard !pendingNotifications.isEmpty else { return }
        let batch = pendingNotifications
        pendingNotifications.removeAll(keepingCapacity: true)
        for notification in batch {
            engine.handleNotification(notification: notification)
        }
    }

    /// Move whatever the engine has reported into the buffer, without
    /// clearing it: `run()` accumulates, `drainEvents()` takes.
    private func collectEvents() {
        while let event = engine.pollEvent() {
            events.append(event)
        }
    }

    /// Take everything reported since the last call, and clear the buffer.
    @discardableResult
    public func drainEvents() -> [Event] {
        collectEvents()
        defer { events.removeAll(keepingCapacity: true) }
        return events
    }

    // MARK: - Invariants

    private func check(_ action: Action) -> Violation? {
        switch action {
        case let .ble(_, op):
            return check(op)
        case let .store(_, slot, _, _), let .load(_, slot), let .erase(_, slot):
            return driverInfo.declaredClass(of: slot) == nil ? .unannouncedSlot(slot) : nil
        default:
            return nil
        }
    }

    private func check(_ op: BleOp) -> Violation? {
        switch op {
        case let .read(service, characteristic), let .unsubscribe(service, characteristic):
            guard driverInfo.declares(service: service, characteristic: characteristic) else {
                return .unannouncedCharacteristic(service: service, characteristic: characteristic)
            }
            return nil

        case let .subscribe(service, characteristic, _):
            guard let declared = driverInfo.gattEntry(service: service, characteristic: characteristic) else {
                return .unannouncedCharacteristic(service: service, characteristic: characteristic)
            }
            // E9: announcing the characteristic is not enough; the driver has
            // to say it subscribes to it.
            return declared.notify == nil
                ? .undeclaredSubscription(service: service, characteristic: characteristic)
                : nil

        case let .write(service, characteristic, data):
            guard driverInfo.declares(service: service, characteristic: characteristic) else {
                return .unannouncedCharacteristic(service: service, characteristic: characteristic)
            }
            if let timedOut = timedOutWrite,
               timedOut.characteristic == characteristic,
               timedOut.data == data,
               !resendable.contains(characteristic)
            {
                return .resentAfterTimeout(characteristic: characteristic, bytes: data.count)
            }
            return nil

        case .connect, .disconnect, .requestFastInterval:
            return nil
        }
    }

    // MARK: - Performing actions

    private func perform(_ action: Action) async -> Completion {
        switch action {
        case let .ble(_, op):
            let result = await services.ble.perform(op)
            record(op, result)
            return .ble(result: result)

        case let .store(_, slot, klass, bytes):
            do {
                try await services.store.store(bytes, slot: slot, class: klass)
                return .stored
            } catch { return .failed }

        case let .load(_, slot):
            do { return .loaded(bytes: try await services.store.load(slot: slot)) } catch { return .failed }

        case let .erase(_, slot):
            do {
                try await services.store.erase(slot: slot)
                return .stored
            } catch { return .failed }

        case let .wrap(_, plaintext):
            do { return .wrapped(bytes: try await services.crypto.wrap(plaintext)) } catch { return .failed }

        case let .unwrap(_, wrapped):
            do { return .secret(secret: try await services.crypto.unwrap(wrapped)) } catch { return .failed }

        case let .keyAgree(_, key, peerPublic):
            do {
                return .secret(secret: try await services.crypto.keyAgree(key: key, peerPublic: peerPublic))
            } catch { return .failed }

        case let .random(_, len):
            return .secret(secret: services.crypto.random(length: Int(len)))

        case let .publicKey(_, key):
            // The public half of a host-held key, for the engine to send to
            // the device.
            do { return .publicKey(bytes: try services.crypto.publicKey(for: key)) } catch { return .failed }
        }
    }

    /// Remember a write that timed out, and forget it once the link has
    /// visibly moved on — a reconnect clears the ambiguity.
    private func record(_ op: BleOp, _ result: BleResult) {
        switch (op, result) {
        case let (.write(_, characteristic, data), .timeout):
            timedOutWrite = (characteristic, data)
        case (.connect, .done), (.disconnect, _):
            timedOutWrite = nil
        default:
            break
        }
    }
}

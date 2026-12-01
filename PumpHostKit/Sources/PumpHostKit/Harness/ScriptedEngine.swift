import Foundation

public extension TherapyState {
    /// Nothing known yet. The generated `TherapyState` is a record of four
    /// enums rather than one enum, so the states a test wants to name are
    /// spelled out here rather than re-declared as a type.
    static let unknownState = TherapyState(mode: .unknown, basal: .unknown, bolus: .unknown, extended: .unknown)
    /// Delivery stopped, which is where `stop()` has to leave the pump.
    static let suspendedState = TherapyState(mode: .suspended, basal: .scheduled, bolus: .idle, extended: .idle)
    static let runningState = TherapyState(mode: .running, basal: .scheduled, bolus: .idle, extended: .idle)
}

/// A `PumpEngine` whose behaviour you write down.
///
/// It is the second conformer of the `PumpEngine` seam, next to the generated
/// `EngineHandle`. It exists because gap 2 of the bindings is real: there is
/// no way to bring a real engine past `Unpaired` from a Swift harness, since
/// the stored session blob is driver-private. Anything the host loop does
/// *after* pairing — invariants, action dispatch, fault handling, timeouts —
/// is therefore tested against this, and nothing here fakes a paired session
/// on the Rust side.
public final class ScriptedEngine: PumpEngine, @unchecked Sendable {
    /// What the engine should ask the host to do for one command, and how the
    /// command ends.
    public struct Script: Sendable {
        public var actions: [@Sendable (UInt32) -> Action]
        public var outcome: @Sendable (_ completions: [BleResult]) -> Outcome
        /// The pump answers this command with a notification rather than in
        /// the write's own response, so the engine stays in flight — and on
        /// its timeout — after the last action is done. This is the shape
        /// that makes a timeout mean anything.
        public var awaitsNotification: Bool

        public init(
            actions: [@Sendable (UInt32) -> Action],
            awaitsNotification: Bool = false,
            outcome: @escaping @Sendable (_ completions: [BleResult]) -> Outcome = { _ in .completed(report: .done) }
        ) {
            self.actions = actions
            self.awaitsNotification = awaitsNotification
            self.outcome = outcome
        }
    }

    private var engineState: EngineState
    private var currentTherapy: TherapyState = .unknownState

    private var scripts: [CommandKind: Script]
    private var queue: [(id: UInt32, command: Command, script: Script)] = []
    private var pendingActions: [(UInt32, Action)] = []
    private var pendingOp: UInt32?
    private var results: [BleResult] = []
    private var eventQueue: [Event] = []
    private var current: (id: UInt32, command: Command, script: Script)?
    private var nextOp: UInt32 = 1
    private var nextCommand: UInt32 = 1
    private var timeout: UInt64?
    private var awaitingNotification = false
    private var lastKnownNow: MonotonicTime = .zero

    /// How long the engine waits for a single host action.
    public var operationTimeout: TimeInterval = 5
    /// Set when a delivering command was interrupted with no confirmation.
    public private(set) var deliveryUncertain = false

    public init(state: EngineState = .paired, scripts: [CommandKind: Script] = [:]) {
        engineState = state
        self.scripts = scripts
    }

    public func setScript(_ script: Script, for kind: CommandKind) { scripts[kind] = script }

    // MARK: - PumpEngine

    public func submit(command: Command) throws -> UInt32 {
        guard queue.count < 8 else { throw BindingError.QueueFull }
        let id = nextCommand
        nextCommand += 1
        let script = (command.kind.flatMap { scripts[$0] }) ?? Script(actions: [])
        queue.append((id, command, script))
        return id
    }

    @discardableResult
    public func stop() -> UInt32 {
        // A stop pre-empts everything, including an in-flight command.
        queue.removeAll()
        pendingActions.removeAll()
        pendingOp = nil
        awaitingNotification = false
        timeout = nil
        if let running = current {
            eventQueue.append(.finished(id: running.id, outcome: .unknown))
            current = nil
        }
        let id = nextCommand
        nextCommand += 1
        currentTherapy = .suspendedState
        eventQueue.append(.finished(id: id, outcome: .completed(report: .done)))
        eventQueue.append(.therapyChanged(therapy: currentTherapy))
        return id
    }

    public func handleCompletion(id: UInt32, completion: Completion) throws {
        guard let pending = pendingOp else {
            throw BindingError.NotPending
        }
        guard pending == id else {
            throw BindingError.Mismatch
        }
        pendingOp = nil
        timeout = nil

        guard case let .ble(result) = completion else { return }
        results.append(result)

        switch result {
        case .timeout, .disconnected, .failed:
            // The host could not confirm the operation. A delivering command
            // must not be resumed from here.
            if let running = current {
                let uncertain = running.command.deliversInsulin
                deliveryUncertain = deliveryUncertain || uncertain
                finish(running, outcome: uncertain ? .unknown : .failed(failure: failure(for: result)))
            }
            pendingActions.removeAll()
        case let .status(code):
            if let running = current {
                finish(running, outcome: .failed(failure: .status(code: code)))
            }
            pendingActions.removeAll()
        case .done, .data, .unrecognized:
            break
        }
    }

    public func handleTimeout(nowMillis: UInt64) {
        lastKnownNow = MonotonicTime(milliseconds: nowMillis)
        timeout = nil
        awaitingNotification = false
        guard let running = current else { return }
        pendingActions.removeAll()
        pendingOp = nil
        // The pump never answered. For anything that delivers, that is
        // "we do not know", not "it failed".
        if running.command.deliversInsulin { deliveryUncertain = true }
        finish(running, outcome: running.command.deliversInsulin ? .unknown : .failed(failure: .host))
    }

    public func handleWallClock(unixMillis _: UInt64) {}

    public func handleLinkLost() {
        pendingActions.removeAll()
        pendingOp = nil
        awaitingNotification = false
        timeout = nil
        if let running = current {
            if running.command.deliversInsulin { deliveryUncertain = true }
            finish(running, outcome: running.command.deliversInsulin ? .unknown : .failed(failure: .disconnected))
        }
    }

    public func handleNotification(notification: PumpNotification) {
        eventQueue.append(.log(
            level: 0,
            line: "notify \(notification.characteristic.uuidString) \(notification.data.count)B"
        ))
        guard awaitingNotification, let running = current else { return }
        awaitingNotification = false
        timeout = nil
        finish(running, outcome: running.script.outcome(results))
    }

    public func pollAction() -> Action? {
        guard pendingOp == nil else { return nil }

        if pendingActions.isEmpty, current == nil, !queue.isEmpty {
            let next = queue.removeFirst()
            current = next
            results.removeAll()
            eventQueue.append(.started(id: next.id))
            pendingActions = next.script.actions.map { make in
                let id = nextOp
                nextOp += 1
                return (id, make(id))
            }
        }

        guard !pendingActions.isEmpty else {
            guard let running = current else { return nil }
            if running.script.awaitsNotification {
                // Settle, but stay in flight on a timeout: the answer is
                // still to come from the pump.
                if !awaitingNotification {
                    awaitingNotification = true
                    timeout = lastKnownNow.advanced(by: operationTimeout).milliseconds
                }
                return nil
            }
            finish(running, outcome: running.script.outcome(results))
            return nil
        }

        let (id, action) = pendingActions.removeFirst()
        pendingOp = id
        return action
    }

    public func pollEvent() -> Event? {
        eventQueue.isEmpty ? nil : eventQueue.removeFirst()
    }

    public func pollTimeout() -> UInt64? { timeout }

    public func state() -> EngineState { engineState }

    public func therapy() -> TherapyState { currentTherapy }

    public func `guard`(command: Command) throws -> Refusal? {
        guard case .paired = engineState else { return .notPaired }
        guard command.kind != nil else { return .unsupported }
        return nil
    }

    // MARK: - Helpers

    private func finish(_ running: (id: UInt32, command: Command, script: Script), outcome: Outcome) {
        current = nil
        eventQueue.append(.finished(id: running.id, outcome: outcome))
    }

    private func failure(for result: BleResult) -> Failure {
        switch result {
        case .disconnected: return .disconnected
        case .timeout, .failed: return .host
        case let .status(code): return .status(code: code)
        default: return .protocol
        }
    }
}

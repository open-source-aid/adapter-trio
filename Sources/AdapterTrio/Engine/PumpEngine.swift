import Foundation

/// The sans-IO driver state machine, as the host sees it.
public protocol PumpEngine: AnyObject, Sendable {
    /// Queue a command.
    func submit(command: Command) throws -> UInt32

    /// Abandon whatever is running and bring delivery back to a known-safe
    /// state.
    @discardableResult
    func stop() -> UInt32

    /// Hand back the result of exactly the action with this id (E1).
    func handleCompletion(id: UInt32, completion: Completion) throws

    /// The monotonic clock reached `pollTimeout()`.
    func handleTimeout(nowMillis: UInt64)

    func handleWallClock(unixMillis: UInt64)

    /// The link dropped.
    func handleLinkLost()

    /// A notification from a characteristic the driver declared `notify`
    /// (E9).
    func handleNotification(notification: PumpNotification)

    /// Next unit of work, or nil when the engine is settled.
    func pollAction() -> Action?

    /// Drain these before every `pollAction`.
    func pollEvent() -> Event?

    /// Monotonic milliseconds at which to call `handleTimeout`, if ever.
    func pollTimeout() -> UInt64?

    func state() -> EngineState

    /// The therapy state machine's current state.
    func therapy() -> TherapyState

    /// Why this command would be refused right now, or nil if it would be
    /// accepted.
    func `guard`(command: Command) throws -> Refusal?
}

/// The generated engine is a `PumpEngine` as it stands: every member above is
/// already on `EngineHandleProtocol`, with the same name and the same
/// signature.
extension EngineHandle: PumpEngine {}

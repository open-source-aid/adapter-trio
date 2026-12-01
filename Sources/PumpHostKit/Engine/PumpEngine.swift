import Foundation

/// The sans-IO driver state machine, as the host sees it.
///
/// This is the seam, and it has exactly two conformers: `EngineHandle`, the
/// generated handle over the real Rust engine, and `ScriptedEngine` in the
/// harness. Keeping it a protocol is what lets the host loop — its invariants,
/// its fault handling, its timeouts — be tested without a radio and without a
/// paired pump.
///
/// Every member below is declared exactly as UniFFI generates it on
/// `EngineHandle`, so the conformance at the bottom of this file is empty.
/// It does no I/O, takes no time and owns no threads: the host drives it by
/// draining `pollAction()`, performing the work, and feeding the answer back
/// through `handleCompletion(id:completion:)`.
///
/// **One serial executor per engine.** An engine is not internally
/// synchronised in any way that makes concurrent use *correct*; `EngineHandle`
/// holds a mutex, but a second queue interleaving `submit` and `pollAction`
/// still breaks rule E1. `PumpHost` owns the engine and is an actor, so every
/// call reaches it from that one executor. The `Sendable` conformance records
/// that ownership rule — it is not permission to ignore it.
public protocol PumpEngine: AnyObject, Sendable {
    /// Queue a command. The returned id identifies it in `Event.finished`.
    func submit(command: Command) throws -> UInt32

    /// Abandon whatever is running and bring delivery back to a known-safe
    /// state. Never refused, never queued behind anything else.
    @discardableResult
    func stop() -> UInt32

    /// Hand back the result of exactly the action with this id (E1).
    func handleCompletion(id: UInt32, completion: Completion) throws

    /// The monotonic clock reached `pollTimeout()`.
    func handleTimeout(nowMillis: UInt64)

    func handleWallClock(unixMillis: UInt64)

    /// The link dropped. Anything in flight finishes as `Unknown` (E8).
    func handleLinkLost()

    /// A notification from a characteristic the driver declared `notify` (E9).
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
    /// accepted. Asking costs nothing and sends nothing to the device.
    func `guard`(command: Command) throws -> Refusal?
}

/// The generated engine is a `PumpEngine` as it stands: every member above is
/// already on `EngineHandleProtocol`, with the same name and the same
/// signature. If this conformance ever stops compiling, the bindings changed
/// the contract and the host has to be read against it again.
extension EngineHandle: PumpEngine {}

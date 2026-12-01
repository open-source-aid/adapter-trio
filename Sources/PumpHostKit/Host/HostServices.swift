import Foundation

// The four things an engine needs from the outside world. All generic: no
// driver, and no pump, appears in any of these. The types they speak in —
// `BleOp`, `BleResult`, `Notification`, `Slot`, `Class`, `SecretBytes` — are
// the generated ones.

/// Performs Bluetooth work for the engine.
///
/// Implementations must not retry on their own. A timeout is a result, not an
/// error to paper over: only the engine knows whether the operation it
/// describes is safe to repeat.
public protocol BleTransport: Sendable {
    func perform(_ op: BleOp) async -> BleResult

    /// Notifications pushed by the peripheral, in arrival order.
    var notifications: AsyncStream<PumpNotification> { get }
}

/// Persists driver state.
///
/// `.monotonic` slots carry replay counters. A store that can serve a stale
/// value after a successful write will let a replayed nonce reach the pump, so
/// an implementation must either be durable through a crash or report failure.
public protocol SecureStore: Sendable {
    func store(_ bytes: Data, slot: Slot, class: Class) async throws
    func load(slot: Slot) async throws -> Data?
    func erase(slot: Slot) async throws
}

/// Key handling the engine delegates rather than doing itself.
public protocol CryptoProvider: Sendable {
    /// Encrypt key material with a host-held key, for storage.
    func wrap(_ plaintext: SecretBytes) async throws -> Data
    func unwrap(_ wrapped: Data) async throws -> SecretBytes
    /// X25519 agreement against the device's public key. `key` names a key the
    /// host holds; it never crosses the ABI as bytes.
    func keyAgree(key: String, peerPublic: Data) async throws -> SecretBytes
    /// The 32-byte public half of the host-held key `key` names, created on
    /// first use and stable afterwards. The private half never crosses this
    /// protocol in either direction.
    ///
    /// A driver that pairs a device needs this: the pump is handed the phone's
    /// public key and answers with its own. `pump-shared` adds the action that
    /// asks for it in API version 2; this is the host side of it, and
    /// `PumpHost` will dispatch to it once the generated `Action` carries the
    /// case.
    func publicKey(for key: String) throws -> Data
    /// Cryptographically secure bytes. Nonces and challenges come from here.
    func random(length: Int) -> Data
}

/// Everything the host needs, in one bag.
public struct HostServices: Sendable {
    public let ble: any BleTransport
    public let store: any SecureStore
    public let crypto: any CryptoProvider
    public let clock: any HostClock
    /// Where the host writes its transcript, line by line, as it runs.
    ///
    /// Generic on purpose: the host knows nothing about the app's logging. An
    /// app that wants these lines in its own log passes a sink; the default
    /// drops them. Lines are redacted at the source — UUIDs, byte counts and
    /// status codes, never payloads or key material.
    public let log: @Sendable (String) -> Void

    public init(
        ble: any BleTransport,
        store: any SecureStore,
        crypto: any CryptoProvider,
        clock: any HostClock = SystemClock(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.log = log
        self.ble = ble
        self.store = store
        self.crypto = crypto
        self.clock = clock
    }
}

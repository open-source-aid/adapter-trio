import Foundation

// The four things an engine needs from the outside world.

/// Performs Bluetooth work for the engine.
public protocol BleTransport: Sendable {
    func perform(_ op: BleOp) async -> BleResult

    /// Notifications pushed by the peripheral, in arrival order.
    var notifications: AsyncStream<PumpNotification> { get }
}

/// Persists driver state.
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
    /// X25519 agreement against the device's public key.
    func keyAgree(key: String, peerPublic: Data) async throws -> SecretBytes
    /// The 32-byte public half of the host-held key `key` names, created on
    /// first use and stable afterwards.
    func publicKey(for key: String) throws -> Data
    /// Cryptographically secure bytes.
    func random(length: Int) -> Data
}

/// Everything the host needs, in one bag.
public struct HostServices: Sendable {
    public let ble: any BleTransport
    public let store: any SecureStore
    public let crypto: any CryptoProvider
    public let clock: any HostClock
    /// Where the host writes its transcript, line by line, as it runs.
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

import Foundation

// Host services that run in process, on virtual time, with faults you choose.
// These let the same `PumpHost` loop that talks to a real pump be driven
// deterministically in a unit test.

/// Virtual host time. Nothing sleeps; the test moves the clock.
public final class VirtualClock: HostClock, @unchecked Sendable {
    private let lock = NSLock()
    private var monotonic: MonotonicTime
    private var wall: UTCTime

    public init(now: MonotonicTime = .zero, wallClock: UTCTime = UTCTime(unixMilliseconds: 1_700_000_000_000)) {
        monotonic = now
        wall = wallClock
    }

    public var now: MonotonicTime { lock.withLock { monotonic } }
    public var wallClock: UTCTime { lock.withLock { wall } }

    /// Nothing sleeps: the clock jumps to the deadline, so a test that drives
    /// a driver which waits on time stays deterministic and instant.
    public func sleep(until deadline: MonotonicTime) async {
        lock.withLock {
            guard deadline.milliseconds > monotonic.milliseconds else { return }
            let delta = deadline.milliseconds - monotonic.milliseconds
            monotonic = deadline
            wall = UTCTime(unixMilliseconds: wall.unixMilliseconds &+ delta)
        }
    }

    public func advance(by interval: TimeInterval) {
        lock.withLock {
            monotonic = monotonic.advanced(by: interval)
            wall = UTCTime(unixMilliseconds: wall.unixMilliseconds &+ UInt64(max(0, interval * 1000)))
        }
    }

    /// Move wall-clock time only, to exercise clock-drift handling.
    public func skewWallClock(by interval: TimeInterval) {
        lock.withLock {
            let delta = Int64(interval * 1000)
            wall = UTCTime(unixMilliseconds: UInt64(max(0, Int64(wall.unixMilliseconds) + delta)))
        }
    }
}

/// A store that keeps everything in memory, and can be told to fail or to
/// roll back — the two ways a real store breaks a monotonic counter.
public final class InMemoryStore: SecureStore, @unchecked Sendable {
    public enum Mode: Sendable {
        case working
        case failing
        /// Accepts writes and silently keeps serving the value before them.
        case rollingBack
    }

    private let lock = NSLock()
    private var slots: [Slot: Data] = [:]
    public var mode: Mode

    public init(mode: Mode = .working) { self.mode = mode }

    public func store(_ bytes: Data, slot: Slot, class _: Class) async throws {
        try lock.withLock {
            switch mode {
            case .working: slots[slot] = bytes
            case .rollingBack: break
            case .failing: throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    public func load(slot: Slot) async throws -> Data? {
        try lock.withLock {
            if case .failing = mode { throw CocoaError(.fileReadUnknown) }
            return slots[slot]
        }
    }

    public func erase(slot: Slot) async throws {
        try lock.withLock {
            if case .failing = mode { throw CocoaError(.fileWriteUnknown) }
            slots[slot] = nil
        }
    }

    public func contents(of slot: Slot) -> Data? { lock.withLock { slots[slot] } }

    /// Seed state as a previous session would have left it.
    public func preload(_ bytes: Data, slot: Slot) { lock.withLock { slots[slot] = bytes } }
}

/// Deterministic stand-in for the real crypto. Not secure, and says so: it is
/// here to make action dispatch testable, never to protect anything.
public struct StubCryptoProvider: CryptoProvider {
    private let fill: UInt8
    public init(fill: UInt8 = 0xAB) { self.fill = fill }

    public func wrap(_ plaintext: SecretBytes) async throws -> Data { Data([0x01]) + plaintext }

    public func unwrap(_ wrapped: Data) async throws -> SecretBytes {
        guard wrapped.first == 0x01 else { throw CocoaError(.coderInvalidValue) }
        return Data(wrapped.dropFirst())
    }

    public func keyAgree(key _: String, peerPublic: Data) async throws -> SecretBytes {
        Data(peerPublic.map { $0 ^ fill })
    }

    /// A deterministic stand-in for a public key: the ref's UTF-8, padded.
    /// Fixed length and fixed shape, and not a point on anything.
    public func publicKey(for key: String) throws -> Data {
        var bytes = Array(key.utf8.prefix(32))
        bytes.append(contentsOf: [UInt8](repeating: fill, count: 32 - bytes.count))
        return Data(bytes)
    }

    /// Counting bytes, so a transcript is stable across runs. Guideline 04
    /// requires `Action::Random` to be a CSPRNG; this is not one, and must
    /// never be mistaken for `CryptoKitCryptoProvider`.
    public func random(length: Int) -> Data { Data((0 ..< length).map { UInt8($0 % 256) }) }
}

/// A fault to hand back instead of whatever the device would have answered.
public enum Fault: Hashable, Sendable {
    case timeout
    case disconnected
    case status(UInt8)
    case failed
}

/// Answers BLE operations from a scripted device, with faults injected at the
/// positions you pick.
///
/// `SimulatedPeripheral` is the seam for the real thing: point it at the
/// `SimDeviceHandle` the bindings expose with `--features sim`, or at
/// `CoreBluetoothTransport`, without the host loop noticing.
public protocol SimulatedPeripheral: Sendable {
    func respond(to op: BleOp) -> BleResult
    /// Anything the device pushes after this operation.
    func notifications(after op: BleOp) -> [PumpNotification]
}

public final class FaultInjectingTransport: BleTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let device: any SimulatedPeripheral
    private var performed = 0
    private var continuation: AsyncStream<PumpNotification>.Continuation?

    /// Fault keyed by how many operations have already been performed.
    public var faultsByStep: [Int: Fault] = [:]
    /// Fault keyed by the characteristic being written.
    public var faultsByCharacteristic: [Uuid: Fault] = [:]
    public private(set) var log: [BleOp] = []

    public let notifications: AsyncStream<PumpNotification>

    public init(device: any SimulatedPeripheral) {
        self.device = device
        var escaped: AsyncStream<PumpNotification>.Continuation?
        notifications = AsyncStream { escaped = $0 }
        continuation = escaped
    }

    deinit { continuation?.finish() }

    public func perform(_ op: BleOp) async -> BleResult {
        let fault: Fault? = lock.withLock {
            log.append(op)
            let step = performed
            performed += 1
            if let fault = faultsByStep[step] { return fault }
            if case let .write(_, characteristic, _) = op {
                return faultsByCharacteristic[characteristic]
            }
            return nil
        }

        if let fault {
            switch fault {
            case .timeout: return .timeout
            case .disconnected: return .disconnected
            case let .status(code): return .status(code: code)
            case .failed: return .failed
            }
        }

        let result = device.respond(to: op)
        for notification in device.notifications(after: op) {
            continuation?.yield(notification)
        }
        return result
    }

    public func reset() {
        lock.withLock {
            performed = 0
            log.removeAll()
            faultsByStep.removeAll()
            faultsByCharacteristic.removeAll()
        }
    }
}

public extension HostServices {
    /// The in-process set: virtual clock, memory store, stub crypto.
    static func inProcess(
        device: any SimulatedPeripheral,
        clock: VirtualClock = VirtualClock(),
        store: InMemoryStore = InMemoryStore()
    ) -> (services: HostServices, transport: FaultInjectingTransport, store: InMemoryStore, clock: VirtualClock) {
        let transport = FaultInjectingTransport(device: device)
        let services = HostServices(ble: transport, store: store, crypto: StubCryptoProvider(), clock: clock)
        return (services, transport, store, clock)
    }
}

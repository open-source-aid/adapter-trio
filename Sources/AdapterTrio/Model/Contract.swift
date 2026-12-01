import Foundation
@_exported import OsaidBindings

// The data model is generated.

// MARK: - Actions

public extension Action {
    /// The id whose completion must quote it back (E1).
    var id: UInt32 { actionId(action: self) }

    /// A short, redacted line for the transcript.
    var transcriptLine: String {
        switch self {
        case let .ble(id, op): return "op#\(id) ble \(op.transcriptLine)"
        case let .store(id, slot, klass, bytes): return "op#\(id) store \(slot) \(klass) \(bytes.count)B"
        case let .load(id, slot): return "op#\(id) load \(slot)"
        case let .erase(id, slot): return "op#\(id) erase \(slot)"
        case let .wrap(id, plaintext): return "op#\(id) wrap Secret(\(plaintext.count) bytes)"
        case let .unwrap(id, wrapped): return "op#\(id) unwrap \(wrapped.count)B"
        case let .keyAgree(id, key, _): return "op#\(id) keyAgree \(key)"
        case let .random(id, len): return "op#\(id) random \(len)B"
        case let .publicKey(id, key): return "op#\(id) publicKey \(key)"
        }
    }
}

public extension BleOp {
    /// Redacted enough to log: UUIDs and byte counts, never payloads.
    var transcriptLine: String {
        switch self {
        case .connect: return "connect"
        case .disconnect: return "disconnect"
        case let .read(_, characteristic): return "read \(characteristic.uuidString)"
        case let .write(_, characteristic, data): return "write \(characteristic.uuidString) \(data.count)B"
        case let .subscribe(_, characteristic, kind): return "subscribe \(characteristic.uuidString) \(kind)"
        case let .unsubscribe(_, characteristic): return "unsubscribe \(characteristic.uuidString)"
        case .requestFastInterval: return "requestFastInterval"
        }
    }
}

// MARK: - Outcomes

public extension Outcome {
    /// The safety-critical case: something was sent and the result is not
    /// known.
    var isDeliveryUncertain: Bool {
        if case .unknown = self { return true }
        return false
    }
}

public extension Command {
    /// `commandKind`, which is fallible across the ABI only because a
    /// `Command` the host made up could carry an unmappable value.
    var kind: CommandKind? { try? commandKind(command: self) }

    /// A command that can only ever reduce delivery.
    var isStopPath: Bool { (try? commandIsStopPath(command: self)) ?? false }

    /// A command that can increase delivery.
    var deliversInsulin: Bool { (try? commandDeliversInsulin(command: self)) ?? false }
}

// MARK: - What a driver declared

public extension DriverInfo {
    /// The declared entry for a characteristic, which carries whether the
    /// driver announced that it subscribes to it.
    func gattEntry(service: Uuid, characteristic: Uuid) -> GattChar? {
        gatt.first { $0.service == service && $0.characteristic == characteristic }
    }

    func declares(service: Uuid, characteristic: Uuid) -> Bool {
        gattEntry(service: service, characteristic: characteristic) != nil
    }

    /// The class a slot was declared with, or nil if it was never declared.
    func declaredClass(of slot: Slot) -> Class? {
        slots.first { $0.slot == slot }?.class
    }

    func supports(_ kind: CommandKind) -> Bool { commands.contains(kind) }

    func feature(_ name: String) -> Bool {
        features.first { $0.name == name }?.enabled ?? false
    }

    /// The characteristics the driver named, by its own names.
    func characteristics(named names: Set<String>) -> Set<Uuid> {
        Set(gatt.filter { names.contains($0.name) }.map(\.characteristic))
    }
}

// MARK: - UUIDs as text

// The ABI carries a `Uuid` and an `Address` as their raw bytes, and the
// bindings deliberately add no parser.

public extension Data {
    /// The hyphenated 36-character form, for a 16-byte `Uuid`.
    var uuidString: String {
        let hex = map { String(format: "%02x", $0) }.joined()
        guard count == 16 else { return hex }
        let characters = Array(hex)
        func part(_ lower: Int, _ upper: Int) -> String { String(characters[lower ..< upper]) }
        return [part(0, 8), part(8, 12), part(12, 16), part(16, 20), part(20, 32)]
            .joined(separator: "-")
    }

    /// Parses the hyphenated or bare hex form into raw bytes.
    static func uuid(_ string: String) -> Data? {
        let hex = Array(string.replacingOccurrences(of: "-", with: ""))
        guard !hex.isEmpty, hex.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: hex.count / 2)
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let byte = UInt8(String(hex[index ... index + 1]), radix: 16) else { return nil }
            bytes.append(byte)
        }
        return bytes
    }
}

// MARK: - One name the generated API cannot keep

/// The generated `Notification` collides with `Foundation.Notification`, so
/// every file that imports both has to qualify it.
public typealias PumpNotification = OsaidBindings.Notification

public extension BleResult {
    /// Redacted: byte counts and status codes, never payloads.
    var transcriptLine: String {
        switch self {
        case .done: return "done"
        case let .data(bytes): return "data \(bytes.count)B"
        case let .status(code): return String(format: "status 0x%02X", code)
        case .timeout: return "timeout"
        case .disconnected: return "disconnected"
        case .failed: return "failed"
        case let .unrecognized(detail): return "unrecognized \(detail)"
        }
    }
}

public extension Completion {
    var transcriptLine: String {
        switch self {
        case let .ble(result): return result.transcriptLine
        case .stored: return "stored"
        case let .loaded(bytes): return bytes.map { "loaded \($0.count)B" } ?? "loaded nothing"
        case let .wrapped(bytes): return "wrapped \(bytes.count)B"
        case .secret: return "secret"
        case let .publicKey(bytes): return "publicKey \(bytes.count)B"
        case .failed: return "failed"
        }
    }
}

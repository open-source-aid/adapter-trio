import Foundation

#if canImport(CoreBluetooth)
import CoreBluetooth

// MARK: - UUID conversion

public extension CBUUID {
    /// The driver's 128-bit `Uuid` as CoreBluetooth wants it.
    convenience init(osaid uuid: Uuid) {
        self.init(string: uuid.uuidString)
    }
}

public extension Uuid {
    /// The Bluetooth SIG base UUID, `00000000-0000-1000-8000-00805F9B34FB`.
    static let bluetoothBase = Data([
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB
    ])

    /// Widens a `CBUUID` to the 128-bit form the driver contract uses.
    init?(widening uuid: CBUUID) {
        let data = uuid.data
        switch data.count {
        case 16:
            self = data
        case 4:
            var bytes = Uuid.bluetoothBase
            bytes.replaceSubrange(0 ..< 4, with: data)
            self = bytes
        case 2:
            var bytes = Uuid.bluetoothBase
            bytes.replaceSubrange(2 ..< 4, with: data)
            self = bytes
        default:
            return nil
        }
    }
}

#endif

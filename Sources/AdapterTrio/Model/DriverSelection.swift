import Foundation
import OsaidBindings

/// Which linked driver a host is for, and the one piece of policy the driver
/// does not declare: which reads the host may repeat after a timeout.
public struct DriverSelection: Sendable {
    public let id: String
    /// Reads that change nothing on the device, so the no-resend rule does
    /// not apply.
    public let resendableCharacteristicNames: Set<String>

    public init(id: String, resendableCharacteristicNames: Set<String> = []) {
        self.id = id
        self.resendableCharacteristicNames = resendableCharacteristicNames
    }

    public var handle: DriverHandle? { driverById(id: id) }

    public var info: DriverInfo? { handle?.info() }

    public func require() throws -> DriverHandle {
        guard let handle else { throw DriverSelectionError.notLinked(id) }
        let info = handle.info()
        guard info.compatible else {
            throw DriverSelectionError.apiVersionMismatch(driver: info.apiVersion, bindings: apiVersion())
        }
        return handle
    }

    public func makeEngine(variant: Variant, config: Config) throws -> any PumpEngine {
        try require().newEngine(variantId: variant.id, config: config)
    }

    public func resendableCharacteristics(in info: DriverInfo) -> Set<Uuid> {
        info.characteristics(named: resendableCharacteristicNames)
    }

    public var resendableCharacteristics: Set<Uuid> {
        info.map(resendableCharacteristics(in:)) ?? []
    }
}

public enum DriverSelectionError: Error, CustomStringConvertible {
    case notLinked(String)
    case apiVersionMismatch(driver: UInt16, bindings: UInt16)

    public var description: String {
        switch self {
        case let .notLinked(id):
            return "the \(id) driver is not linked into this build of the bindings"
        case let .apiVersionMismatch(driver, bindings):
            return "the driver speaks contract version \(driver), these bindings speak \(bindings)"
        }
    }
}

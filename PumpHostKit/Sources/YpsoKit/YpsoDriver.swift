import Foundation
import PumpHostKit

/// The YpsoPump driver, as this build links it.
///
/// There is no descriptor here. The GATT table, the slot list, the command
/// set, the variants and the feature flags all come from the registry in the
/// bindings — `driverById(id:)` returns the driver `pump-ypso` itself
/// declares. The previous version of this file was a hand-copy of
/// `pump-ypso/src/driver.rs`, and it had drifted: it announced twenty-four
/// characteristics where the driver announces nineteen. That table is a
/// safety boundary the host enforces, so a copy of it is a liability.
///
/// What is left is the Ypso-specific part the bindings genuinely do not
/// carry: which reads the *host* considers safe to repeat after a timeout.
/// That is host policy, not driver data, which is why the driver does not
/// declare it.
public enum YpsoDriver {
    /// `DriverInfo.id`, as `pump-ypso` declares it.
    public static let id = "ypso"

    /// The linked driver, or nil when this build was compiled without
    /// `--features driver-ypso`.
    public static var handle: DriverHandle? { driverById(id: id) }

    /// What the driver declares about itself. Nil when it is not linked.
    public static var info: DriverInfo? { handle?.info() }

    /// The driver, or a thrown explanation of why it is not here.
    public static func require() throws -> DriverHandle {
        guard let handle else { throw YpsoDriverError.notLinked }
        guard handle.info().compatible else {
            throw YpsoDriverError.apiVersionMismatch(
                driver: handle.info().apiVersion,
                bindings: apiVersion()
            )
        }
        return handle
    }

    /// A fresh engine for one device, for the variant this advertisement
    /// matched.
    public static func makeEngine(variant: Variant, config: Config) throws -> any PumpEngine {
        try require().newEngine(variantId: variant.id, config: config)
    }

    // MARK: - Host policy

    /// Reads that are safe to repeat after a timeout: they change nothing on
    /// the pump, so the host's no-resend rule does not apply to them.
    ///
    /// Named rather than spelled out as UUIDs, so this file still carries no
    /// copy of the driver's table — `resendableCharacteristics(in:)` looks
    /// each name up in the `DriverInfo` the driver itself announced, and a
    /// renamed characteristic drops out of the set rather than silently
    /// matching the wrong one.
    public static let resendableCharacteristicNames: Set<String> = [
        "pump base version",
        "master software version",
        "settings version",
        "history version",
        "control version",
        "bolus status",
        "extended read"
    ]

    /// The resendable set, resolved against a `DriverInfo`.
    public static func resendableCharacteristics(in info: DriverInfo) -> Set<Uuid> {
        info.characteristics(named: resendableCharacteristicNames)
    }

    /// The resendable set for the linked driver.
    public static var resendableCharacteristics: Set<Uuid> {
        info.map(resendableCharacteristics(in:)) ?? []
    }
}

public enum YpsoDriverError: Error, CustomStringConvertible {
    /// Built without `--features driver-ypso`.
    case notLinked
    /// The driver speaks a different contract version than these bindings.
    case apiVersionMismatch(driver: UInt16, bindings: UInt16)

    public var description: String {
        switch self {
        case .notLinked:
            return "the pump-ypso driver is not linked into this build of the bindings"
        case let .apiVersionMismatch(driver, bindings):
            return "pump-ypso speaks contract version \(driver), these bindings speak \(bindings)"
        }
    }
}

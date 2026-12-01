import Foundation
import AdapterTrio

// The one Ypso-specific piece of session import: whose parser to ask.

/// `pump_ypso::inspect_session`, across the ABI.
public struct YpsoSessionValidator: SessionBlobValidator {
    public init() {}

    public func inspect(_ blob: SecretBytes) throws -> SessionSummary {
        try ypsoInspectSession(blob: blob)
    }
}

public extension YpsoDriver {
    /// A `SessionImport` for one YpsoPump.
    static func sessionImport(
        services: HostServices,
        variantId: String = "ypso",
        config: Config
    ) throws -> SessionImport {
        let handle = try require()
        let info = handle.info()
        return SessionImport(
            driverInfo: info,
            services: services,
            validator: YpsoSessionValidator(),
            resendable: resendableCharacteristics(in: info),
            makeEngine: { try handle.newEngine(variantId: variantId, config: config) }
        )
    }
}

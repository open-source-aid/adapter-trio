import Foundation
import PumpHostKit

// The one Ypso-specific piece of session import: whose parser to ask.
//
// `pump-ypso` cannot pair a pump — `Command.pair` is refused as unsupported —
// so a YpsoPump reaches `EngineState.paired` only by loading a session blob
// that something else produced. Everything about importing one is generic and
// lives in `PumpHostKit`; what is here is the driver's own validator, reached
// through the bindings, plus the wiring that saves a caller from repeating
// the driver lookup.

/// `pump_ypso::inspect_session`, across the ABI.
///
/// Three lines on purpose. The parser is the driver's — the same code the
/// engine loads a session through — so a blob this accepts is a blob that
/// engine will accept, and there is no second implementation to drift.
public struct YpsoSessionValidator: SessionBlobValidator {
    public init() {}

    public func inspect(_ blob: SecretBytes) throws -> SessionSummary {
        try ypsoInspectSession(blob: blob)
    }
}

public extension YpsoDriver {
    /// A `SessionImport` for one YpsoPump.
    ///
    /// `config` is the same configuration the running engine uses: the
    /// confirmation step builds a fresh engine from it and checks that it
    /// comes up paired on what was just written. `services` must be the
    /// services that engine will run against — the store and the keystore are
    /// where the session lands, and a session wrapped by one keystore cannot
    /// be unwrapped by another.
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

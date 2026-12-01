import Foundation
import AdapterTrio

/// The YpsoPump driver as this build links it.
///
/// No descriptor here: the GATT table, slots, commands, variants and feature
/// flags come from the registry in the bindings. A hand-copy of them drifted
/// once — nineteen characteristics announced as twenty-four — and that table
/// is a safety boundary the host enforces.
public enum YpsoDriver {
    public static let selection = DriverSelection(
        id: "ypso",
        resendableCharacteristicNames: [
            "pump base version",
            "master software version",
            "settings version",
            "history version",
            "control version",
            "bolus status",
            "extended read"
        ]
    )

    public static let id = selection.id
    public static var handle: DriverHandle? { selection.handle }
    public static var info: DriverInfo? { selection.info }
    public static func require() throws -> DriverHandle { try selection.require() }
    public static func makeEngine(variant: Variant, config: Config) throws -> any PumpEngine {
        try selection.makeEngine(variant: variant, config: config)
    }

    public static func resendableCharacteristics(in info: DriverInfo) -> Set<Uuid> {
        selection.resendableCharacteristics(in: info)
    }

    public static var resendableCharacteristics: Set<Uuid> { selection.resendableCharacteristics }
}

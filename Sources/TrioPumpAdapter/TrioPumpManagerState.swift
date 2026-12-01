import Foundation
@preconcurrency import LoopKit
import PumpHostKit

/// Everything the adapter remembers across launches.
///
/// `DeviceManager` persists this as a property-list dictionary, so every value
/// here is plist-representable. Two things deliberately are *not* kept:
///
/// * **The session.** It lives in `Slot::Session`, wrapped by the host's own
///   keystore. This state never holds key material, and never will.
/// * **`Limits`.** They come from the device, in `Event.deviceInfo`, not from
///   `DriverInfo`, so a stale copy could promise a grid the pump does not
///   have. The grid is re-read on every connect, and until it arrives the
///   adapter uses the conservative fallback in `TrioPumpAdapterDefaults` and
///   says so.
public struct TrioPumpManagerState: Sendable, Equatable {
    /// The pump serial, as the device reported it. Part of every history
    /// record's identity, so it is kept.
    public var pumpSerial: String?
    public var pumpFirmware: String?
    public var pumpAddress: Data?
    /// The driver variant this pump matched.
    public var variantId: String?

    /// The keychain namespace every secret about this pump is filed under:
    /// `Slot.session`, the host key that wraps it, the monotonic counters and
    /// the server keys.
    ///
    /// It is **not** derived from the serial, and that is the whole point.
    /// Setup writes a session *before* any serial is known — the serial comes
    /// out of the pairing record, in the same breath as the write — so a
    /// namespace keyed on `pumpSerial` names one store while the import runs
    /// and a different one immediately afterwards, and the pairing that was
    /// just imported becomes invisible to the engine that has to read it.
    ///
    /// So it is minted once, when a manager is first built, and then carried
    /// in `rawState` for the life of that pairing. It survives the serial
    /// arriving, it survives `unpair()` (which erases the session but leaves
    /// the monotonic slots alone — see `unpair()`'s own note on nonce reuse),
    /// and a second pump set up later gets a namespace of its own because it
    /// is a second manager, built from an empty `rawState`.
    ///
    /// The app's setup environment writes through a `KeychainStore` of its
    /// own, so it has to be given *this* string — see
    /// `TrioPumpManager.registerSetupEnvironmentFactory`.
    ///
    /// ## What happens to a pairing stored under the old rule
    ///
    /// Before this field existed the namespace was `pumpSerial ?? "unpaired"`.
    /// A `rawState` that has a serial but no namespace is therefore read back
    /// with the serial as its namespace, and keeps reading the store it was
    /// written to; from then on the value is pinned in `rawState` and never
    /// moves again. Nothing stored under `"unpaired"` is recovered, because
    /// nothing written there was ever readable afterwards — that is the bug.
    public var storageNamespace: String

    /// The pump's time zone. Trio schedules basal in it.
    public var timeZone: TimeZone
    public var insulinType: InsulinType?

    public var lastSync: Date?
    /// How far delivery is accounted for, as last published to LoopKit. It
    /// never moves past delivery this adapter has not accounted for.
    public var lastReconciliation: Date?
    /// The highest history sequence already handed to Trio. The next read
    /// starts after it.
    public var lastHistorySequence: UInt32

    /// A dose this adapter commanded.
    ///
    /// One record, three jobs, and they are the same job seen from three
    /// sides:
    ///
    /// * While it is delivering it is the dose reported *mutable*, before the
    ///   pump can be lost, under an identity that never changes.
    /// * After a link loss it is what pump history finalizes against.
    /// * Once it is finished it is kept a while longer, because a history
    ///   record that matches nothing here is a dose somebody started on the
    ///   pump itself.
    public struct CommandedDose: Sendable, Equatable {
        /// The dose's identity for its whole life. Minted when the command is
        /// submitted and never derived from anything that changes while it is
        /// delivering.
        public var identifier: String
        public var startDate: Date
        public var requestedMilliunits: UInt32
        public var deliveredMilliunits: UInt32
        public var automatic: Bool
        /// Nil while the pump may still be delivering it.
        public var finishedDate: Date?

        public init(
            identifier: String,
            startDate: Date,
            requestedMilliunits: UInt32,
            deliveredMilliunits: UInt32 = 0,
            automatic: Bool,
            finishedDate: Date? = nil
        ) {
            self.identifier = identifier
            self.startDate = startDate
            self.requestedMilliunits = requestedMilliunits
            self.deliveredMilliunits = deliveredMilliunits
            self.automatic = automatic
            self.finishedDate = finishedDate
        }

        public var isInFlight: Bool { finishedDate == nil }

        /// The bytes the identity travels in. `NewPumpEvent` derives
        /// `syncIdentifier` from them, so they are byte-for-byte the same on
        /// every report of this dose.
        public var raw: Data { Data(identifier.utf8) }
    }

    /// Every dose this adapter commanded recently, delivering or finished.
    public var commandedDoses: [CommandedDose]

    /// Every temp basal this adapter commanded recently, running or over.
    ///
    /// This pump has no native temp basal — one is emulated with a suspension
    /// and an extended bolus — and the records that emulation leaves are
    /// fragments of truncated windows, not a description of the rate. So the
    /// commanded rate is the record, exactly as it is for a pump whose temp
    /// basal is native.
    public var commandedTempBasals: [CommandedTempBasal]

    /// The commanded temp basal still running at `date`, if any.
    public func runningTempBasal(at date: Date) -> CommandedTempBasal? {
        commandedTempBasals.last { $0.startDate <= date && $0.endDate > date }
    }

    public struct CommandedTempBasal: Sendable, Equatable {
        public var identifier: String
        public var startDate: Date
        public var milliunitsPerHour: UInt32
        public var seconds: UInt64

        public var endDate: Date { startDate.addingTimeInterval(TimeInterval(seconds)) }

        public init(identifier: String, startDate: Date, milliunitsPerHour: UInt32, seconds: UInt64) {
            self.identifier = identifier
            self.startDate = startDate
            self.milliunitsPerHour = milliunitsPerHour
            self.seconds = seconds
        }
    }

    /// The dose the pump may still be delivering, if any.
    public var inFlightDose: CommandedDose? { commandedDoses.first { $0.isInFlight } }

    /// When this adapter began keeping the record above.
    ///
    /// A history record older than this cannot be compared against anything,
    /// so no claim is made about who programmed it — the alternative would be
    /// to call every dose from before an upgrade the user's.
    public var doseRecordStart: Date?

    /// When the pump's clock was last put to the app's. The driver decides
    /// whether an adjustment is needed; this only paces how often it is asked.
    public var lastClockSync: Date?

    /// The CoreBluetooth identifier the pump's address resolved to, so a
    /// relaunch connects without scanning for it again. iOS keeps the bond
    /// against this identifier, so it is also what keeps the pairing usable.
    public var peripheralIdentifier: UUID?

    /// How often the pump's status is re-read, beside Trio's own five-minute
    /// loop. The driver polls rather than subscribing — it declares no notify
    /// characteristic — so this is the only thing that makes a suspension, a
    /// reservoir change or a bolus started on the pump visible quickly.
    /// Shorter costs battery on both ends.
    public var statusRefreshInterval: TimeInterval = 10

    /// The profile the pump is running, as last read. A percent temp basal is
    /// resolved against this, so it is kept rather than re-read every time.
    public var basalProfile: [BasalSegment]

    /// Latched by an `Outcome.unknown` and cleared only by a status read that
    /// says the engine no longer considers delivery uncertain. Never cleared
    /// by a retry, because there is never a retry.
    public var deliveryIsUncertain: Bool

    public var reservoirCapacityMilliunits: UInt32?

    public init(
        pumpSerial: String? = nil,
        pumpFirmware: String? = nil,
        pumpAddress: Data? = nil,
        variantId: String? = nil,
        timeZone: TimeZone = .current,
        insulinType: InsulinType? = nil,
        lastSync: Date? = nil,
        lastHistorySequence: UInt32 = 0,
        basalProfile: [BasalSegment] = [],
        deliveryIsUncertain: Bool = false,
        reservoirCapacityMilliunits: UInt32? = nil,
        storageNamespace: String? = nil
    ) {
        // A state built in code and never round-tripped still needs one; a
        // serial, when there is one, is the namespace anything written before
        // this field existed went to.
        commandedDoses = []
        commandedTempBasals = []
        self.storageNamespace = storageNamespace ?? pumpSerial ?? Self.mintNamespace()
        self.pumpSerial = pumpSerial
        self.pumpFirmware = pumpFirmware
        self.pumpAddress = pumpAddress
        self.variantId = variantId
        self.timeZone = timeZone
        self.insulinType = insulinType
        self.lastSync = lastSync
        self.lastHistorySequence = lastHistorySequence
        self.basalProfile = basalProfile
        self.deliveryIsUncertain = deliveryIsUncertain
        self.reservoirCapacityMilliunits = reservoirCapacityMilliunits
    }

    /// One per pairing, and never derived from anything the pump says.
    static func mintNamespace() -> String { "pump." + UUID().uuidString }

    /// A fresh dose identity, scoped to this pump's own namespace so two
    /// pumps on one phone can never mint the same one.
    func mintDoseIdentifier() -> String { storageNamespace + ".dose." + UUID().uuidString }
}

// MARK: - Raw state

public extension TrioPumpManagerState {
    init(rawState: [String: Any]) {
        self.init()
        pumpSerial = rawState["pumpSerial"] as? String
        // Stored once and then never moved. A state written before this
        // field existed falls back to the rule it was written under, so a
        // pairing already on a device is still found; a fresh one keeps the
        // namespace minted above, which is what setup will write to.
        if let stored = rawState["storageNamespace"] as? String, !stored.isEmpty {
            storageNamespace = stored
        } else if let serial = pumpSerial, !serial.isEmpty {
            storageNamespace = serial
        }
        pumpFirmware = rawState["pumpFirmware"] as? String
        pumpAddress = rawState["pumpAddress"] as? Data
        variantId = rawState["variantId"] as? String
        if let seconds = rawState["timeZoneSeconds"] as? Int, let zone = TimeZone(secondsFromGMT: seconds) {
            timeZone = zone
        }
        if let raw = rawState["insulinType"] as? Int {
            insulinType = InsulinType(rawValue: raw)
        }
        lastSync = rawState["lastSync"] as? Date
        lastReconciliation = rawState["lastReconciliation"] as? Date
        doseRecordStart = rawState["doseRecordStart"] as? Date
        lastClockSync = rawState["lastClockSync"] as? Date
        peripheralIdentifier = (rawState["peripheralIdentifier"] as? String).flatMap(UUID.init(uuidString:))
        statusRefreshInterval = (rawState["statusRefreshInterval"] as? NSNumber)?.doubleValue ?? 10
        commandedTempBasals = (rawState["commandedTempBasals"] as? [[String: Any]] ?? []).compactMap { raw in
            guard let identifier = raw["identifier"] as? String,
                  let startDate = raw["startDate"] as? Date,
                  let rate = (raw["milliunitsPerHour"] as? NSNumber)?.uint32Value,
                  let seconds = (raw["seconds"] as? NSNumber)?.uint64Value
            else { return nil }
            return CommandedTempBasal(
                identifier: identifier, startDate: startDate,
                milliunitsPerHour: rate, seconds: seconds
            )
        }
        if let doses = rawState["commandedDoses"] as? [[String: Any]] {
            commandedDoses = doses.compactMap { raw in
                guard let identifier = raw["identifier"] as? String,
                      let startDate = raw["startDate"] as? Date,
                      let requested = (raw["requestedMilliunits"] as? NSNumber)?.uint32Value
                else { return nil }
                return CommandedDose(
                    identifier: identifier,
                    startDate: startDate,
                    requestedMilliunits: requested,
                    deliveredMilliunits: (raw["deliveredMilliunits"] as? NSNumber)?.uint32Value ?? 0,
                    automatic: raw["automatic"] as? Bool ?? false,
                    finishedDate: raw["finishedDate"] as? Date
                )
            }
        }
        lastHistorySequence = (rawState["lastHistorySequence"] as? NSNumber)?.uint32Value ?? 0
        deliveryIsUncertain = rawState["deliveryIsUncertain"] as? Bool ?? false
        reservoirCapacityMilliunits = (rawState["reservoirCapacityMilliunits"] as? NSNumber)?.uint32Value
        if let segments = rawState["basalProfile"] as? [[String: Any]] {
            basalProfile = segments.compactMap { segment in
                guard let start = (segment["startSecs"] as? NSNumber)?.uint64Value,
                      let rate = (segment["milliunitsPerHour"] as? NSNumber)?.uint32Value
                else { return nil }
                return BasalSegment(startSecs: start, milliunitsPerHour: rate)
            }
        }
    }

    var rawValue: [String: Any] {
        var raw: [String: Any] = [
            "storageNamespace": storageNamespace,
            "timeZoneSeconds": timeZone.secondsFromGMT(),
            "lastHistorySequence": NSNumber(value: lastHistorySequence),
            "deliveryIsUncertain": deliveryIsUncertain,
            "basalProfile": basalProfile.map {
                [
                    "startSecs": NSNumber(value: $0.startSecs),
                    "milliunitsPerHour": NSNumber(value: $0.milliunitsPerHour)
                ] as [String: Any]
            }
        ]
        raw["pumpSerial"] = pumpSerial
        raw["pumpFirmware"] = pumpFirmware
        raw["pumpAddress"] = pumpAddress
        raw["variantId"] = variantId
        raw["lastSync"] = lastSync
        raw["lastReconciliation"] = lastReconciliation
        raw["doseRecordStart"] = doseRecordStart
        raw["lastClockSync"] = lastClockSync
        raw["peripheralIdentifier"] = peripheralIdentifier?.uuidString
        raw["statusRefreshInterval"] = NSNumber(value: statusRefreshInterval)
        if !commandedTempBasals.isEmpty {
            raw["commandedTempBasals"] = commandedTempBasals.map { t in
                [
                    "identifier": t.identifier,
                    "startDate": t.startDate,
                    "milliunitsPerHour": NSNumber(value: t.milliunitsPerHour),
                    "seconds": NSNumber(value: t.seconds)
                ] as [String: Any]
            }
        }
        if !commandedDoses.isEmpty {
            raw["commandedDoses"] = commandedDoses.map { dose in
                var entry: [String: Any] = [
                    "identifier": dose.identifier,
                    "startDate": dose.startDate,
                    "requestedMilliunits": NSNumber(value: dose.requestedMilliunits),
                    "deliveredMilliunits": NSNumber(value: dose.deliveredMilliunits),
                    "automatic": dose.automatic
                ]
                entry["finishedDate"] = dose.finishedDate
                return entry
            }
        }
        if let insulinType { raw["insulinType"] = insulinType.rawValue }
        if let reservoirCapacityMilliunits {
            raw["reservoirCapacityMilliunits"] = NSNumber(value: reservoirCapacityMilliunits)
        }
        return raw
    }
}

/// What the adapter offers before the device has told it anything.
///
/// These are *placeholders*, and the gap is real: `Limits` and `Capabilities`
/// arrive in `Event.deviceInfo`, from the pump, while LoopKit asks for
/// `onboardingSupportedBolusVolumes` and friends before any pump exists. The
/// values below are a conservative grid — never finer than a pump is likely to
/// offer, so a value picked during onboarding is one the device can still
/// honour — and every one of them is replaced by the device's own `Bounds` as
/// soon as the engine reports them.
public enum TrioPumpAdapterDefaults {
    /// 0.05 U steps to 30 U.
    public static let bolusVolumes: [Double] = stride(from: 0.05, through: 30.0, by: 0.05).map { $0 }
    /// 0.05 U/h steps to 15 U/h.
    public static let basalRates: [Double] = stride(from: 0.05, through: 15.0, by: 0.05).map { $0 }
    public static let maximumBolusVolumes: [Double] = stride(from: 0.05, through: 30.0, by: 0.05).map { $0 }
    public static let maximumBasalScheduleEntryCount = 24
    /// One hour, because a pump that holds 24 slots holds one per hour and
    /// nothing in between. Offering half hours lets the schedule editor build
    /// a profile the pump refuses outright, long after the user typed it.
    public static let minimumBasalScheduleEntryDuration = TimeInterval(60 * 60)
    /// 3 mL at U100.
    public static let reservoirCapacityUnits: Double = 300
}

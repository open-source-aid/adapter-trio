import Foundation
@preconcurrency import LoopKit

/// Everything the adapter remembers across launches.
public struct TrioPumpManagerState: Sendable, Equatable {
    /// The pump serial, as the device reported it.
    public var pumpSerial: String?
    public var pumpFirmware: String?
    public var pumpAddress: Data?
    /// The driver variant this pump matched.
    public var variantId: String?

    /// The keychain namespace every secret about this pump is filed under:
    /// `Slot.session`, the host key that wraps it, the monotonic counters and
    /// the server keys.
    public var storageNamespace: String

    /// The pump's time zone.
    public var timeZone: TimeZone
    public var insulinType: InsulinType?

    public var lastSync: Date?
    /// How far delivery is accounted for, as last published to LoopKit.
    public var lastReconciliation: Date?
    /// The highest history sequence already handed to Trio.
    public var lastHistorySequence: UInt32

    /// A dose this adapter commanded.
    public struct CommandedDose: Sendable, Equatable {
        /// The dose's identity for its whole life.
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

        /// The bytes the identity travels in.
        public var raw: Data { Data(identifier.utf8) }
    }

    /// Every dose this adapter commanded recently, delivering or finished.
    public var commandedDoses: [CommandedDose]

    /// Every temp basal this adapter commanded recently, running or over.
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
    public var doseRecordStart: Date?

    /// When the pump's clock was last put to the app's.
    public var lastClockSync: Date?

    /// The CoreBluetooth identifier the pump's address resolved to, so a
    /// relaunch connects without scanning for it again.
    public var peripheralIdentifier: UUID?

    /// How often the pump's status is re-read, beside Trio's own five-minute
    /// loop.
    public var statusRefreshInterval: TimeInterval = 10

    /// The profile the pump is running, as last read.
    public var basalProfile: [BasalSegment]

    /// Latched by an `Outcome.unknown` and cleared only by a status read that
    /// says the engine no longer considers delivery uncertain.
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
        // Stored once and then never moved.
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
public enum TrioPumpAdapterDefaults {
    /// 0.05 U steps to 30 U.
    public static let bolusVolumes: [Double] = stride(from: 0.05, through: 30.0, by: 0.05).map { $0 }
    /// 0.05 U/h steps to 15 U/h.
    public static let basalRates: [Double] = stride(from: 0.05, through: 15.0, by: 0.05).map { $0 }
    public static let maximumBolusVolumes: [Double] = stride(from: 0.05, through: 30.0, by: 0.05).map { $0 }
    public static let maximumBasalScheduleEntryCount = 24
    /// One hour, because a pump that holds 24 slots holds one per hour and
    /// nothing in between.
    public static let minimumBasalScheduleEntryDuration = TimeInterval(60 * 60)
    /// 3 mL at U100.
    public static let reservoirCapacityUnits: Double = 300
}

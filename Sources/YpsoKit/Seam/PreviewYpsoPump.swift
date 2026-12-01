import Foundation
import AdapterTrio

// A conformer with no pump behind it.
//
// This is what the previews and the unit tests drive, and it is the only
// implementation of the seam in this package. It answers from values handed
// to it at construction: no radio, no keychain, no engine.
//
// ## The fixture rule
//
// No fixture here holds key material, and none ever should. There is no
// session blob, no password, no private key and no link. The types this seam
// returns — `ImportedSession`, `ImportedServerKey` — are built so that there
// is no way back to a secret from what they carry, and a fixture that smuggled
// one in would be a secret checked into git for the sake of a preview.
// `YpsoKitUITests` asserts that nothing rendered contains the bytes of a test
// key, which is the same rule enforced from the other end.

/// A pump that does nothing, for previews and tests.
public final class PreviewYpsoPump: YpsoPumpUIDriver, @unchecked Sendable {
    public let driverInfo: DriverInfo?
    private let discovered: [DiscoveredPump]
    private let bonding: [BondingState]
    private let initialBonding: BondingState
    private let sessionResult: Result<ImportedSession, any Error>
    private let serverKeyResult: Result<ImportedServerKey, any Error>
    private let inspectResult: Result<ImportedServerKey, any Error>
    private let selectResult: Result<Void, any Error>
    private let unpairResult: Result<Void, any Error>
    private let protection: HostKeyProtection
    private let snapshots: [YpsoPumpSnapshot]
    private let readiness: YpsoPairingReadiness
    private let pairResult: YpsoPairingResult
    private let recorder = PairingRecorder()
    /// A link an app would be holding for the flow, handed over once.
    private let links = WaitingLink()

    public init(
        driverInfo: DriverInfo? = PreviewYpsoPump.driverInfoFixture,
        discovered: [DiscoveredPump] = PreviewYpsoPump.discoveredFixtures,
        initialBonding: BondingState = .unknown,
        bonding: [BondingState] = [],
        sessionResult: Result<ImportedSession, any Error> = .success(PreviewYpsoPump.sessionFixture),
        serverKeyResult: Result<ImportedServerKey, any Error> = .success(PreviewYpsoPump.serverKeyFixture),
        inspectResult: Result<ImportedServerKey, any Error>? = nil,
        selectResult: Result<Void, any Error> = .success(()),
        unpairResult: Result<Void, any Error> = .success(()),
        protection: HostKeyProtection = .secureEnclaveSealed,
        snapshots: [YpsoPumpSnapshot] = [PreviewYpsoPump.pairedSnapshot],
        readiness: YpsoPairingReadiness = PreviewYpsoPump.readyToPair,
        pairResult: YpsoPairingResult = .paired,
        waitingLink: URL? = nil
    ) {
        self.readiness = readiness
        self.pairResult = pairResult
        self.driverInfo = driverInfo
        self.discovered = discovered
        self.initialBonding = initialBonding
        self.bonding = bonding
        self.sessionResult = sessionResult
        self.serverKeyResult = serverKeyResult
        self.inspectResult = inspectResult ?? serverKeyResult
        self.selectResult = selectResult
        self.unpairResult = unpairResult
        self.protection = protection
        self.snapshots = snapshots
        links.hold(waitingLink)
    }

    // MARK: A link the app is holding

    /// Handed over once, as the seam says. A second call answers nil, which
    /// is what makes "one link, one import" testable from here.
    public func claimWaitingLink() async -> URL? { links.claim() }

    /// How many times the flow asked for a link.
    public var waitingLinkClaims: Int { links.claims }

    // MARK: Scanning

    public func discoveredPumps() -> AsyncStream<DiscoveredPump> {
        let found = discovered
        return AsyncStream { continuation in
            for pump in found { continuation.yield(pump) }
            continuation.finish()
        }
    }

    public func stopDiscovery() async {}

    public func adopt(address _: Data, serial _: String) async throws {}

    public func select(_: DiscoveredPump) async throws {
        try selectResult.get()
    }

    // MARK: Bonding

    public var bondingState: BondingState { initialBonding }

    public func bondingStates() -> AsyncStream<BondingState> {
        let states = bonding
        return AsyncStream { continuation in
            for state in states { continuation.yield(state) }
            continuation.finish()
        }
    }

    public func beginBonding() async {}

    // MARK: Importing

    /// Records what it was offered, so a test can say *which* link reached
    /// the import and how many times — the question behind burn-once, asked
    /// at the one boundary this package owns.
    public func importSession(from source: SessionImportSource) async throws -> ImportedSession {
        recorder.record(session: source)
        return try sessionResult.get()
    }

    public func inspectServerKeyLink(_ link: URL) async throws -> ImportedServerKey {
        recorder.record(inspected: link)
        return try inspectResult.get()
    }

    public func importServerKey(from link: URL) async throws -> ImportedServerKey {
        recorder.record(serverKey: link)
        return try serverKeyResult.get()
    }

    /// Every link `inspectServerKeyLink` was offered, in order.
    public var inspectedServerKeyLinks: [URL] { recorder.inspectedLinks }

    /// Every source `importSession` was offered, in order.
    public var importedSessionSources: [SessionImportSource] { recorder.sessionSources }
    /// Every link `importServerKey` was offered, in order.
    public var importedServerKeyLinks: [URL] { recorder.serverKeyLinks }

    public var keyProtection: HostKeyProtection { protection }

    // MARK: Pairing

    public func pairingReadiness() async -> YpsoPairingReadiness { readiness }

    /// Answers whatever it was built with, and counts the attempts — which is
    /// how a test says "this was not retried" rather than hoping it was not.
    public var statusRefreshInterval: TimeInterval { get async { 10 } }
    public func setStatusRefreshInterval(_: TimeInterval) async {}
    public var statusRefreshChoices: [TimeInterval] { [5, 10, 30, 60, 300] }
    public var basalFallbackCycles: Int { get async { 3 } }
    public func setBasalFallbackCycles(_: Int) async {}
    public var basalFallbackChoices: [Int] { [0, 1, 2, 3, 4, 5, 6] }
    public func syncPumpLog() async -> String { "1 024 records, 7 daily totals" }

    public func lastPairingTrace() async -> [String] { [] }

    public func pairPump() async -> YpsoPairingResult {
        recorder.record()
        return pairResult
    }

    /// How many times `pairPump()` has been called.
    public var pairAttempts: Int { recorder.count }

    // MARK: Settings

    public func snapshot() async -> YpsoPumpSnapshot {
        snapshots.first ?? YpsoPumpSnapshot(engineState: .unpaired)
    }

    public func snapshotUpdates() -> AsyncStream<YpsoPumpSnapshot> {
        let values = snapshots
        return AsyncStream { continuation in
            for value in values { continuation.yield(value) }
            continuation.finish()
        }
    }

    public func unpair() async throws {
        try unpairResult.get()
    }
}

/// What the preview pump was asked to do, kept without being an actor.
///
/// `PreviewYpsoPump` is `@unchecked Sendable` and holds only immutable
/// fixtures; this is the one mutable thing on it, so it carries its own lock
/// rather than loosening the rule for the whole class.
///
/// It holds no secret: a `SessionImportSource` is a URL the operating system
/// handed over, nothing is decoded here, and nothing in it is ever rendered.
private final class PairingRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0
    private var sessions: [SessionImportSource] = []
    private var serverKeys: [URL] = []
    private var inspected: [URL] = []

    func record() { lock.withLock { attempts += 1 } }
    var count: Int { lock.withLock { attempts } }

    func record(session source: SessionImportSource) { lock.withLock { sessions.append(source) } }
    func record(serverKey link: URL) { lock.withLock { serverKeys.append(link) } }
    func record(inspected link: URL) { lock.withLock { self.inspected.append(link) } }

    var sessionSources: [SessionImportSource] { lock.withLock { sessions } }
    var serverKeyLinks: [URL] { lock.withLock { serverKeys } }
    var inspectedLinks: [URL] { lock.withLock { inspected } }
}

/// The one link a preview pump may be holding, and the count of the times it
/// was asked for.
///
/// Lock-guarded for the same reason as `PairingRecorder`. It holds a URL the
/// operating system would have handed over; nothing here decodes it, renders
/// it or keeps it after it has been claimed.
private final class WaitingLink: @unchecked Sendable {
    private let lock = NSLock()
    private var url: URL?
    private var asked = 0

    func hold(_ url: URL?) { lock.withLock { self.url = url } }

    func claim() -> URL? {
        lock.withLock {
            asked += 1
            defer { url = nil }
            return url
        }
    }

    var claims: Int { lock.withLock { asked } }
}

// MARK: - Fixtures

public extension PreviewYpsoPump {
    /// Everything in place: a chosen pump, a pairing record, a filed key, and
    /// a bond iOS confirmed.
    static var readyToPair: YpsoPairingReadiness {
        YpsoPairingReadiness(
            hasSelectedPump: true,
            hasPairingRecord: true,
            pumpSerial: "10045678",
            serverKey: .present,
            bonding: .bonded
        )
    }

    /// The common first visit: everything but the key.
    static var missingServerKey: YpsoPairingReadiness {
        YpsoPairingReadiness(
            hasSelectedPump: true,
            hasPairingRecord: true,
            pumpSerial: "10045678",
            serverKey: .absent,
            bonding: .bonded
        )
    }

    /// No pairing record, so no serial and no authorization password.
    static var missingPairingRecord: YpsoPairingReadiness {
        YpsoPairingReadiness(
            hasSelectedPump: true,
            hasPairingRecord: false,
            pumpSerial: nil,
            serverKey: .cannotTell,
            bonding: .unknown
        )
    }

    /// Bonded state iOS reported as failed.
    static var bondingFailed: YpsoPairingReadiness {
        YpsoPairingReadiness(
            hasSelectedPump: true,
            hasPairingRecord: true,
            pumpSerial: "10045678",
            serverKey: .present,
            bonding: .failed(.notCompleted)
        )
    }
}

public extension PreviewYpsoPump {
    /// A driver that says what `pump-ypso` says, without needing the bindings
    /// to have been built. Only the fields a screen reads are filled.
    static var driverInfoFixture: DriverInfo {
        DriverInfo(
            id: "ypso",
            name: "YpsoPump",
            kind: .pump,
            version: "0.1.0",
            apiVersion: 1,
            protocol: "ypso",
            ble: BleMatch(namePrefixes: ["YpsoPump"], serviceUuids: [], manufacturerId: nil),
            gatt: [],
            variants: [variantFixture],
            commands: [],
            features: [],
            slots: [],
            nominal: nominalFixture,
            compatible: true
        )
    }

    /// Nothing measurable: a preview renders no limits, and claiming figures
    /// here would be inventing them. The family facts are the only honest part.
    static var nominalFixture: Nominal {
        Nominal(
            limits: NominalLimits(
                bolus: nil,
                basal: nil,
                tempBasalPercent: nil,
                tempBasalAbsolute: nil,
                tempBasalDuration: nil,
                extendedBolusDuration: nil
            ),
            capabilities: NominalCapabilities(
                reservoirCapacityMilliunits: nil,
                maxProfileSegments: nil,
                minSegmentSeconds: nil,
                history: true,
                dailyTotals: false,
                patch: false
            )
        )
    }

    static var variantFixture: Variant {
        Variant(id: "ypsopump", name: "mylife YpsoPump", nominal: nil)
    }

    static func advertisement(name: String?, address: [UInt8], rssi: Int8 = -62) -> Advertisement {
        Advertisement(
            address: Data(address),
            name: name,
            serviceUuids: [],
            manufacturerId: nil,
            manufacturerData: Data(),
            rssi: rssi
        )
    }

    static func discovered(name: String?, address: [UInt8], rssi: Int8 = -62) -> DiscoveredPump {
        DiscoveredPump(
            advertisement: advertisement(name: name, address: address, rssi: rssi),
            match: DriverMatch(driverId: "ypso", variant: variantFixture, address: Data(address))
        )
    }

    static var discoveredFixtures: [DiscoveredPump] {
        [
            discovered(name: "YpsoPump 10045678", address: [0xEC, 0x2A, 0xF0, 0x01, 0x02, 0x03]),
            discovered(name: "YpsoPump 10099999", address: [0xEC, 0x2A, 0xF0, 0x04, 0x05, 0x06], rssi: -81),
            discovered(name: nil, address: [0xEC, 0x2A, 0xF0, 0x07, 0x08, 0x09], rssi: -90)
        ]
    }

    /// An imported pairing. Carries a serial, an address and the leading byte
    /// of each credential code — a probe letter, not a credential — and that
    /// is all `ImportedSession` can carry.
    static var sessionFixture: ImportedSession {
        ImportedSession(
            serial: 10_045_678,
            address: Data([0xEC, 0x2A, 0xF0, 0x01, 0x02, 0x03]),
            version: 1,
            keyless: false,
            credentialCodes: [0x41],
            origin: .deeplink
        )
    }

    /// The same, arriving as a file rather than a link, so it carries no
    /// exposure warning.
    static var sessionFromFileFixture: ImportedSession {
        ImportedSession(
            serial: 10_045_678,
            address: Data([0xEC, 0x2A, 0xF0, 0x01, 0x02, 0x03]),
            version: 1,
            keyless: false,
            credentialCodes: [0x41],
            origin: .file
        )
    }

    /// A filed server key. The fingerprint is eight hex characters of the
    /// *public* half, which is what Pendora shows for comparison.
    static var serverKeyFixture: ImportedServerKey {
        ImportedServerKey(
            serial: "10045678",
            slot: 3,
            fingerprint: "9f1c04be",
            protection: .secureEnclaveSealed,
            // A real transfer names the pump's address — it is what the
            // hand-over adopts the pump by. A fixture without one describes a
            // bundle that cannot occur, and hides the path that uses it.
            address: Data([0xEC, 0x2A, 0xF0, 0x00, 0xAE, 0x0E])
        )
    }

    static var pairedSnapshot: YpsoPumpSnapshot {
        YpsoPumpSnapshot(
            engineState: .paired,
            status: PumpStatus(
                therapy: TherapyState(
                    mode: .running,
                    basal: .scheduled,
                    bolus: .idle,
                    extended: .idle
                ),
                batteryPercent: 72,
                reservoirMilliunits: 148_500,
                basalMilliunitsPerHour: 950,
                clockLocalSeconds: nil,
                deliveryUncertain: false,
                alarms: []
            ),
            lastCommunication: Date(timeIntervalSinceReferenceDate: 765_000_000),
            serial: 10_045_678
        )
    }

    static var unpairedSnapshot: YpsoPumpSnapshot {
        YpsoPumpSnapshot(engineState: .unpaired)
    }

    static var alarmingSnapshot: YpsoPumpSnapshot {
        YpsoPumpSnapshot(
            engineState: .paired,
            status: PumpStatus(
                therapy: TherapyState(
                    mode: .suspended,
                    basal: .temporary(rate: .percent(percent: 40), seconds: 1800),
                    bolus: .immediate(requestedMilliunits: 2500, deliveredMilliunits: 1200),
                    extended: .running(milliunits: 4000, seconds: 7200)
                ),
                batteryPercent: 9,
                reservoirMilliunits: 4300,
                basalMilliunitsPerHour: 0,
                clockLocalSeconds: nil,
                deliveryUncertain: true,
                alarms: [Alarm(kind: .reservoirLow, code: 12), Alarm(kind: .batteryLow, code: 7)]
            ),
            lastCommunication: Date(timeIntervalSinceReferenceDate: 765_000_000),
            serial: 10_045_678
        )
    }
}

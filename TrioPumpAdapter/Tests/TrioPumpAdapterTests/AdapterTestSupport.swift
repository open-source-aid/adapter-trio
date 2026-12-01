import Foundation
@testable import LoopKit
import PumpHostKit
@testable import TrioPumpAdapter
import XCTest

// A pump on the bench: `ScriptedEngine` for the driver, `HostServices.inProcess`
// for the radio, the store and the clock. No hardware, no session, no secrets.

/// A device that answers everything and pushes nothing.
struct SilentDevice: SimulatedPeripheral {
    func respond(to _: BleOp) -> BleResult { .done }
    func notifications(after _: BleOp) -> [PumpNotification] { [] }
}

enum TestDriver {
    static let service = Data(repeating: 0xA1, count: 16)
    static let characteristic = Data(repeating: 0xB2, count: 16)

    /// Steps of 0.05 U for a bolus, 0.05 U/h for basal, 15-minute temp basals.
    static let limits = Limits(
        bolus: BoundsInsulin(min: 50, max: 30000, tiers: [TierInsulin(from: 0, step: 50)]),
        basal: BoundsBasalRate(min: 0, max: 15000, tiers: [TierBasalRate(from: 0, step: 50)]),
        tempBasalPercent: nil,
        tempBasalAbsolute: BoundsBasalRate(min: 0, max: 15000, tiers: [TierBasalRate(from: 0, step: 50)]),
        tempBasalDuration: BoundsDuration(min: 900, max: 86400, tiers: [TierDuration(from: 0, step: 900)]),
        extendedBolusDuration: nil
    )

    /// The same pump, but one that only takes percentages — the case Trio has
    /// to resolve against the active profile.
    static let percentOnlyLimits = Limits(
        bolus: limits.bolus,
        basal: limits.basal,
        tempBasalPercent: BoundsPercent(min: 0, max: 200, tiers: [TierPercent(from: 0, step: 10)]),
        tempBasalAbsolute: nil,
        tempBasalDuration: limits.tempBasalDuration,
        extendedBolusDuration: nil
    )

    static let capabilities = Capabilities(
        reservoirCapacityMilliunits: 300_000,
        maxProfileSegments: 24,
        minSegmentSeconds: 1800,
        history: true,
        dailyTotals: true,
        patch: false
    )

    /// Every command a delivery build declares.
    /// `.pair` is in both lists on purpose: `pump-ypso` declares it
    /// unconditionally, because pairing is not delivery and a status-only
    /// build still has to be able to key a pump.
    static let deliveryCommands: [CommandKind] = [
        .status, .pair, .unpair, .bolus, .tempBasal, .cancelTempBasal, .readClock, .syncClock,
        .readHistory, .readBasalProfile, .setBasalProfile, .suspend, .resume, .setDeliveryLimits
    ]

    /// What is left when the bindings are built without `--features delivery`:
    /// no bolus, no temp basal, no profile write, no resume. The stop paths
    /// stay, because stopping must work when starting does not.
    static let statusOnlyCommands: [CommandKind] = [
        .status, .pair, .unpair, .cancelTempBasal, .readClock, .syncClock, .readHistory,
        .readBasalProfile, .suspend
    ]

    /// A driver that declares nothing measurable. Nominal figures are the
    /// family's claim, not a test's: a fixture that invented them would let a
    /// test pass against numbers no pump ever reported.
    static let noNominal = Nominal(
        limits: NominalLimits(
            bolus: nil, basal: nil, tempBasalPercent: nil,
            tempBasalAbsolute: nil, tempBasalDuration: nil, extendedBolusDuration: nil
        ),
        capabilities: NominalCapabilities(
            reservoirCapacityMilliunits: nil, maxProfileSegments: nil,
            minSegmentSeconds: nil, history: true, dailyTotals: false, patch: false
        )
    )

    static func info(delivery: Bool) -> DriverInfo {
        DriverInfo(
            id: "test-pump",
            name: "Test Pump",
            kind: .pump,
            version: "0.0.1",
            apiVersion: apiVersion(),
            protocol: "test",
            ble: BleMatch(namePrefixes: ["TEST"], serviceUuids: [service], manufacturerId: nil),
            gatt: [GattChar(name: "control", service: service, characteristic: characteristic, notify: nil)],
            variants: [Variant(id: "test", name: "Test", nominal: nil)],
            commands: delivery ? deliveryCommands : statusOnlyCommands,
            features: [Feature(name: "delivery", enabled: delivery)],
            slots: [SlotDeclaration(slot: .session, class: .secret)],
            nominal: noNominal,
            compatible: true
        )
    }

    static let deviceInfo = DeviceInfo(
        serial: "TEST0001",
        firmware: "1.0",
        variant: "test",
        limits: limits,
        capabilities: capabilities,
        versions: [ServiceVersion(service: "history", version: "1.1")]
    )

    static func deviceInfo(limits: Limits) -> DeviceInfo {
        DeviceInfo(
            serial: "TEST0001",
            firmware: "1.0",
            variant: "test",
            limits: limits,
            capabilities: capabilities,
            versions: [ServiceVersion(service: "history", version: "1.1")]
        )
    }

    /// One write, then whatever outcome the test asked for.
    static func script(outcome: @escaping @Sendable ([BleResult]) -> Outcome) -> ScriptedEngine.Script {
        ScriptedEngine.Script(
            actions: [{ id in
                .ble(id: id, op: .write(service: service, characteristic: characteristic, data: Data([0x01])))
            }],
            outcome: outcome
        )
    }
}

/// A manager wired to a scripted engine, plus the handles a test needs to
/// reach in and check what actually went out over the radio.
@MainActor
final class TestRig {
    let engine: any PumpEngine
    let session: PumpHostSession
    let manager: TrioPumpManager
    let transport: FaultInjectingTransport
    let clock: VirtualClock
    let store: InMemoryStore
    let delegateQueue = DispatchQueue(label: "TrioPumpAdapterTests.delegate")

    init(
        delivery: Bool = true,
        engineState: EngineState = .paired,
        state: TrioPumpManagerState = TrioPumpManagerState(timeZone: TimeZone(secondsFromGMT: 0)!),
        scripts: [CommandKind: ScriptedEngine.Script] = [:],
        engine: (any PumpEngine)? = nil,
        environment: (any PumpSetupEnvironment)? = nil
    ) {
        let info = TestDriver.info(delivery: delivery)
        let (services, transport, store, clock) = HostServices.inProcess(device: SilentDevice())
        self.transport = transport
        self.clock = clock
        self.store = store
        self.engine = engine ?? ScriptedEngine(state: engineState, scripts: scripts)
        session = PumpHostSession(driverInfo: info, engine: self.engine, services: services)
        manager = TrioPumpManager(state: state, session: session, driverInfo: info, environment: environment)
        manager.delegateQueue = delegateQueue
    }

    /// Tell the adapter what the device reported, without a device.
    func reportDeviceInfo(limits: Limits = TestDriver.limits) {
        manager.apply(deviceInfo: TestDriver.deviceInfo(limits: limits))
    }

    func settle() async {
        await session.start()
        await manager.refreshPairingState()
    }

    /// Every BLE operation the host actually performed.
    var bleOperations: [BleOp] { transport.log }

    var writes: Int {
        transport.log.filter { if case .write = $0 { return true } else { return false } }.count
    }
}

// MARK: - Completion handlers as values

extension TrioPumpManager {
    func bolus(units: Double) async -> PumpManagerError? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UncheckedSendable<PumpManagerError?>, Never>) in
            enactBolus(decisionId: nil, units: units, activationType: .manualNoRecommendation) {
                continuation.resume(returning: UncheckedSendable($0))
            }
        }.value
    }

    func tempBasal(unitsPerHour: Double, duration: TimeInterval) async -> PumpManagerError? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UncheckedSendable<PumpManagerError?>, Never>) in
            enactTempBasal(decisionId: nil, unitsPerHour: unitsPerHour, for: duration) {
                continuation.resume(returning: UncheckedSendable($0))
            }
        }.value
    }

    func suspend() async -> Error? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UncheckedSendable<Error?>, Never>) in
            suspendDelivery { continuation.resume(returning: UncheckedSendable($0)) }
        }.value
    }
}

func adapterError(_ error: Error?) -> TrioPumpAdapterError? {
    switch error {
    case let pumpError as PumpManagerError:
        switch pumpError {
        case let .communication(underlying),
             let .configuration(underlying),
             let .connection(underlying),
             let .deviceState(underlying):
            return underlying as? TrioPumpAdapterError
        case .uncertainDelivery:
            return nil
        }
    default:
        return error as? TrioPumpAdapterError
    }
}

func isUncertainDelivery(_ error: Error?) -> Bool {
    if case .uncertainDelivery? = error as? PumpManagerError { return true }
    return false
}

/// A `ScriptedEngine` that can be told to refuse the next command.
///
/// `Outcome.refused` is the engine saying "nothing was sent", and the only way
/// to exercise that path honestly is to have an engine refuse before any
/// action is polled. Everything else is forwarded unchanged.
final class GuardedEngine: PumpEngine, @unchecked Sendable {
    let inner: ScriptedEngine
    private let lock = NSLock()
    private var _refusal: Refusal?

    init(inner: ScriptedEngine) { self.inner = inner }

    var refusal: Refusal? {
        get { lock.withLock { _refusal } }
        set { lock.withLock { _refusal = newValue } }
    }

    func `guard`(command: Command) throws -> Refusal? {
        if let refusal { return refusal }
        return try inner.guard(command: command)
    }

    func submit(command: Command) throws -> UInt32 { try inner.submit(command: command) }
    func stop() -> UInt32 { inner.stop() }
    func handleCompletion(id: UInt32, completion: Completion) throws {
        try inner.handleCompletion(id: id, completion: completion)
    }

    func handleTimeout(nowMillis: UInt64) { inner.handleTimeout(nowMillis: nowMillis) }
    func handleWallClock(unixMillis: UInt64) { inner.handleWallClock(unixMillis: unixMillis) }
    func handleLinkLost() { inner.handleLinkLost() }
    func handleNotification(notification: PumpNotification) { inner.handleNotification(notification: notification) }
    func pollAction() -> Action? { inner.pollAction() }
    func pollEvent() -> Event? { inner.pollEvent() }
    func pollTimeout() -> UInt64? { inner.pollTimeout() }
    func state() -> EngineState { inner.state() }
    func therapy() -> TherapyState { inner.therapy() }
}

@MainActor
extension TestRig {
    /// A rig whose engine can refuse, for the `refused` half of the
    /// refused/unknown pair.
    static func refusing(
        scripts: [CommandKind: ScriptedEngine.Script] = [:]
    ) -> (rig: TestRig, engine: GuardedEngine) {
        let inner = ScriptedEngine(state: .paired, scripts: scripts)
        let guarded = GuardedEngine(inner: inner)
        let rig = TestRig(engine: guarded)
        return (rig, guarded)
    }
}

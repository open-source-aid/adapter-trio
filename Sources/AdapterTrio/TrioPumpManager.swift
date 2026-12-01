import Foundation
import OsaidBindings
import HealthKit
@preconcurrency import LoopKit

/// Trio's `PumpManager`, driving a `PumpHost`.
public final class TrioPumpManager: PumpManager, @unchecked Sendable {
    // MARK: - Identity

    /// Stable across releases: `DeviceCatalog` keys persisted pump state on
    /// it.
    public static var pluginIdentifier: String { "OpenSourceAidPump" }

    /// The `os_log` subsystem the host transcript goes to.
    public static let logSubsystem = "org.opensourceaid.pumphost"

    /// Where the transcript lands on disk, beside the app's own logs.
    public static let transcriptURL: URL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("logs/pumphost.log")

    /// Everywhere the transcript goes: the system log, a file beside the
    /// app's own logs, and — once there is a delegate — LoopKit's device log.
    static let hostLog: @Sendable (String) -> Void = { [
        osLog = TranscriptLog.sink(subsystem: logSubsystem),
        file = TranscriptLog.fileSink(at: transcriptURL)
    ] line in
        osLog(line)
        file(line)
        deviceLogSink?(line)
    }

    /// Second home for the host transcript, beside `os_log`: LoopKit's device
    /// log, which the app persists and exports.
    private static let sinkLock = NSLock()
    nonisolated(unsafe) private static var _deviceLogSink: (@Sendable (String) -> Void)?
    static var deviceLogSink: (@Sendable (String) -> Void)? {
        get { sinkLock.withLock { _deviceLogSink } }
        set { sinkLock.withLock { _deviceLogSink = newValue } }
    }

    public var localizedTitle: String { lock.withLock { driverDisplayName } }

    public var debugDescription: String {
        let (state, status, pairing, capability) = lock.withLock {
            (self.state, self.cachedStatus, self.pairingState, self.capability)
        }
        return """
        ## TrioPumpManager
        * driver: \(driverDisplayName)
        * pairing: \(pairing.localizedDescription)
        * delivery in this build: \(capability.canDeliver ? "enabled" : "NOT BUILT")
        * commands: \(capability.commands.sorted { "\($0)" < "\($1)" }.map { "\($0)" }.joined(separator: ", "))
        * serial: \(state.pumpSerial ?? "unknown")
        * lastSync: \(String(describing: state.lastSync))
        * deliveryIsUncertain: \(status.deliveryIsUncertain)
        """
    }

    // MARK: - Stored state

    let lock = NSLock()
    let session: PumpHostSession
    let driverDisplayName: String

    var state: TrioPumpManagerState
    var cachedStatus: PumpManagerStatus
    var pairingState: PumpPairingState
    var capability: DeliveryCapability
    /// The device's own grid, once it has reported one.
    var limits: Limits?
    var capabilities: Capabilities?
    weak var delegate: PumpManagerDelegate?
    var statusObservers: [StatusObserver] = []
    var progressReporter: TrioDoseProgressReporter?

    // The setup screens' half of `PumpUIDriver`.
    var environment: any PumpSetupEnvironment
    /// Where the engine last said it was.
    var engineState: EngineState = .loading
    /// The last `PumpStatus` the pump reported, as reported.
    var lastPumpStatus: PumpStatus?
    /// The pump's own basal rate, as last written to the log.
    var loggedPumpBasalMilliunitsPerHour: UInt32??
    /// When the host last got an answer out of the pump.
    var lastCommunication: Date?
    var snapshotContinuations: [UUID: AsyncStream<PumpSnapshot>.Continuation] = [:]
    /// What the *stored* session says, when that has changed under a running
    /// engine.
    var storedPairing: EngineState?

    struct StatusObserver {
        weak var observer: PumpManagerStatusObserver?
        let queue: DispatchQueue
    }

    private var _delegateQueue: DispatchQueue?

    public var delegateQueue: DispatchQueue! {
        get { lock.withLock { _delegateQueue } ?? DispatchQueue.main }
        set { lock.withLock { _delegateQueue = newValue } }
    }

    public var pumpManagerDelegate: PumpManagerDelegate? {
        get { lock.withLock { delegate } }
        set { lock.withLock { delegate = newValue } }
    }

    // MARK: - The environment a manager is born with

    // Trio only learns about a manager through
    // `pumpManagerOnboarding(didCreatePumpManager:)`, and the setup flow
    // sends that *after* a pairing has been imported.
    private static let environmentFactoryLock = NSLock()
    private nonisolated(unsafe) static var environmentFactory: (@Sendable (String) -> (any PumpSetupEnvironment)?)?

    /// Teach every manager built from here on how to get the setup half of
    /// its UI seam.
    public static func registerSetupEnvironmentFactory(
        _ factory: (@Sendable (String) -> (any PumpSetupEnvironment)?)?
    ) {
        environmentFactoryLock.withLock { environmentFactory = factory }
    }

    /// Where the pump screen reads and writes the app's basal-fallback count.
    public struct BasalFallbackAccess: Sendable {
        public let read: @Sendable () -> Int
        public let write: @Sendable (Int) -> Void

        public init(read: @escaping @Sendable () -> Int, write: @escaping @Sendable (Int) -> Void) {
            self.read = read
            self.write = write
        }
    }

    private static let basalFallbackLock = NSLock()
    nonisolated(unsafe) private static var _basalFallbackAccess: BasalFallbackAccess?
    static var basalFallbackAccess: BasalFallbackAccess? {
        basalFallbackLock.withLock { _basalFallbackAccess }
    }

    public static func registerBasalFallbackAccess(_ access: BasalFallbackAccess?) {
        basalFallbackLock.withLock { _basalFallbackAccess = access }
    }

    /// What the registered factory makes for `namespace`, or nil when there
    /// is no factory or it declined.
    public static func makeSetupEnvironment(namespace: String) -> (any PumpSetupEnvironment)? {
        let factory = environmentFactoryLock.withLock { environmentFactory }
        return factory?(namespace)
    }

    // MARK: - Construction

    /// The designated initialiser.
    public init(
        state: TrioPumpManagerState,
        session: PumpHostSession,
        driverInfo: DriverInfo,
        driverDisplayName: String? = nil,
        environment: (any PumpSetupEnvironment)? = nil
    ) {
        self.state = state
        self.session = session
        self.environment = environment
            ?? Self.makeSetupEnvironment(namespace: state.storageNamespace)
            ?? UnconfiguredSetupEnvironment()
        self.driverDisplayName = driverDisplayName ?? driverInfo.name
        capability = DeliveryCapability(driverInfo: driverInfo)
        pairingState = .loading
        cachedStatus = PumpManagerStatus(
            timeZone: state.timeZone,
            device: Self.device(state: state, driverInfo: driverInfo),
            pumpBatteryChargeRemaining: nil,
            basalDeliveryState: nil,
            bolusState: .noBolus,
            insulinType: state.insulinType,
            deliveryIsUncertain: state.deliveryIsUncertain
        )
        startObservingEngine()
    }

    /// `DeviceManager`'s restore path.
    public convenience init?(rawState: RawStateValue) {
        let state = TrioPumpManagerState(rawState: rawState)
        guard let session = try? TrioPumpManager.makeDefaultSession(state: state) else { return nil }
        self.init(state: state, session: session, driverInfo: session.driverInfo)
    }

    deinit {
        // A screen awaiting `snapshotUpdates()` would otherwise wait for a
        // manager that no longer exists.
        for continuation in snapshotContinuations.values { continuation.finish() }
    }

    public var rawState: RawStateValue { lock.withLock { state.rawValue } }

    /// The keychain namespace this manager's secrets live under, for whoever
    /// has to write into the same store — the app's setup environment, and
    /// nothing else.
    public var storageNamespace: String { lock.withLock { state.storageNamespace } }

    /// The history sync running right now, if one is.
    var historyTask: Task<Void, Never>?
    /// Whether a full read of the pump's own log is under way.
    var logScanRunning = false

    /// The address binding in flight, so concurrent commands share one scan.
    private var bindTask: Task<Void, Never>?

    /// The periodic status poll.
    private var pollTask: Task<Void, Never>?

    /// Fired once when a delivering command first reports progress.
    var deliveryStartedHook: (@Sendable () -> Void)?

    /// Set while the user's own cancellation is in flight.
    var isCancelling = false

    /// Answers a caller exactly once, whichever comes first: the pump
    /// starting to deliver, or the command settling.
    final class AnswerOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var answered = false
        func claim() -> Bool {
            lock.withLock {
                defer { answered = true }
                return !answered
            }
        }
    }

    /// What the pump's status is re-read at, beside Trio's own loop.
    public var pollInterval: TimeInterval {
        get { lock.withLock { state.statusRefreshInterval } }
        set { store { $0.statusRefreshInterval = max(5, newValue) } }
    }

    /// The choices offered in the pump's settings.
    public static let statusRefreshChoices: [TimeInterval] = [5, 10, 30, 60, 300]

    public struct HistorySyncState: Sendable, Equatable {
        public let startedAt: Date
        public let steps: Int
    }

    /// Wait for the background history walk.
    func historySyncCompleted(within deadline: TimeInterval = 5) async {
        let until = Date().addingTimeInterval(deadline)
        while Date() < until {
            if let task = lock.withLock({ historyTask }) { return await task.value }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    public func historySync() async -> HistorySyncState? {
        guard lock.withLock({ historyTask != nil }) else { return nil }
        guard let progress = await session.progress() else { return nil }
        return HistorySyncState(startedAt: progress.startedAt, steps: progress.steps)
    }

    /// Whatever command is running, for a screen that would otherwise show
    /// nothing while a basal schedule goes out an hour at a time.
    public var commandProgress: PumpCommandProgress? {
        get async {
            guard let progress = await session.progress() else { return nil }
            return PumpCommandProgress(startedAt: progress.startedAt, steps: progress.steps)
        }
    }

    /// The app-side session: the linked driver, CoreBluetooth, the keychain
    /// and CryptoKit.
    private static let selectionLock = NSLock()
    /// The first linked driver until the app names one. An app that ships
    /// more than one driver, or one with resendable reads, sets this at
    /// launch.
    nonisolated(unsafe) private static var _selection = DriverSelection(
        id: drivers().first?.info().id ?? ""
    )
    public static var selection: DriverSelection {
        get { selectionLock.withLock { _selection } }
        set { selectionLock.withLock { _selection = newValue } }
    }

    public static var deliveryIsBuiltIn: Bool { DeliveryCapability.isBuiltIntoThisBuild }

    public static func makeDefaultSession(state: TrioPumpManagerState) throws -> PumpHostSession {
        let handle = try selection.require()
        let info = handle.info()
        guard let variant = info.variants.first(where: { $0.id == state.variantId }) ?? info.variants.first else {
            throw TrioPumpAdapterError.driverNotLinked
        }
        // Not the serial: setup writes a session before any serial is known,
        // and a namespace that changed when the serial arrived would leave
        // the pairing that was just imported in a store nothing reads again.
        let namespace = state.storageNamespace
        // Handed back so a relaunch connects straight away.
        var known: [Address: UUID] = [:]
        if let address = state.pumpAddress, let identifier = state.peripheralIdentifier {
            known[address] = identifier
        }
        let engine = try handle.newEngine(
            variantId: variant.id,
            config: Config(address: state.pumpAddress, utcOffsetSecs: Int32(state.timeZone.secondsFromGMT()))
        )
        let services = HostServices(
            ble: CoreBluetoothTransport(
                knownPeripherals: known,
                restoreIdentifier: "org.nightscout.TrioPumpAdapter"
            ),
            store: KeychainStore(namespace: namespace),
            crypto: CryptoKitCryptoProvider(namespace: namespace),
            log: Self.hostLog
        )
        return PumpHostSession(
            driverInfo: info,
            engine: engine,
            services: services,
            resendable: selection.resendableCharacteristics(in: info)
        )
    }

    private static func device(state: TrioPumpManagerState, driverInfo: DriverInfo) -> HKDevice {
        HKDevice(
            name: driverInfo.name,
            manufacturer: driverInfo.name,
            model: driverInfo.protocol,
            hardwareVersion: nil,
            firmwareVersion: state.pumpFirmware,
            softwareVersion: driverInfo.version,
            localIdentifier: state.pumpSerial,
            udiDeviceIdentifier: nil
        )
    }

    // MARK: - Lifecycle

    /// Start the host loop and let the engine settle.
    public func start() {
        Self.deviceLogSink = { [weak self] line in self?.log(level: 1, line: line) }
        let session = session
        Task { [weak self] in
            // Live events, as the engine reports them.
            await session.setEventObserver { [weak self] events in
                self?.handle(events: events)
            }
            await session.start()
            guard let self else { return }
            await self.bindPumpAddress()
            await self.refreshPairingState()
            self.startPolling()
        }
    }

    /// Re-read the pump's status on its own cadence.
    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.pollInterval
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, self.pumpPairingState.isPaired else { continue }
                await self.refreshStatus()
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// One status read, applied.
    func refreshStatus() async {
        await bindPumpAddress()
        let run = await session.submit(.status)
        applyOutcome(events: run.events)
        guard case let .completed(.status(status)) = run.result else { return }
        apply(pumpStatus: status)
        store { $0.lastSync = Date() }
    }

    /// Tie the address the driver addresses this pump by to a peripheral
    /// CoreBluetooth will connect to.
    func bindPumpAddress(timeout: TimeInterval = 20) async {
        // Every command path asks for this, so the scan must happen once and
        // the rest must wait on that one rather than each starting their own.
        let existing: Task<Void, Never>? = lock.withLock { bindTask }
        if let existing {
            await existing.value
            return
        }
        let task = Task { await self.scanAndBind(timeout: timeout) }
        lock.withLock { bindTask = task }
        await task.value
        lock.withLock { bindTask = nil }
    }

    private func scanAndBind(timeout: TimeInterval) async {
        guard let address = lock.withLock({ state.pumpAddress }),
              let transport = await session.bluetooth,
              !transport.knows(address)
        else { return }
        let driverId = driverInfo?.id

        // A pump iOS is still connected to does not advertise, so a scan
        // cannot see it.
        let services = Set((driverInfo?.gatt ?? []).map(\.service))
        for advertisement in transport.connected(withServices: Array(services)) {
            guard let claimed = DiscoveredPumpFilter.claimed(advertisement, driverId: driverId),
                  (claimed.match.address ?? advertisement.address) == address,
                  transport.bind(address, toAdvertised: advertisement.address)
            else { continue }
            store { $0.peripheralIdentifier = transport.peripheralIdentifiers[address] }
            Self.hostLog("bound the pump's address to a peripheral iOS already holds")
            return
        }

        let search = Task { () -> Bool in
            for await advertisement in transport.scan(matching: nil) {
                if Task.isCancelled { return false }
                guard let claimed = DiscoveredPumpFilter.claimed(advertisement, driverId: driverId) else {
                    continue
                }
                // No derived address means the driver has nothing better than
                // what the scan reported, so that is the address to compare.
                guard (claimed.match.address ?? advertisement.address) == address else { continue }
                return transport.bind(address, toAdvertised: advertisement.address)
            }
            return false
        }
        let limit = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            search.cancel()
        }
        let bound = await search.value
        limit.cancel()
        transport.stopScan()
        if let identifier = transport.peripheralIdentifiers[address] {
            store { $0.peripheralIdentifier = identifier }
        }
        Self.hostLog(
            bound
                ? "bound the pump's address to a scanned peripheral"
                : "no advertisement claimed this address within \(Int(timeout)) s"
        )
    }

    public func refreshPairingState() async {
        applyEngineState(await session.currentEngineState())
    }

    /// The pairing state, for a screen that has to say why nothing works yet.
    public var pumpPairingState: PumpPairingState { lock.withLock { pairingState } }

    /// What this build can be asked to do.
    public var deliveryCapability: DeliveryCapability { lock.withLock { capability } }

    public var isOnboarded: Bool { lock.withLock { pairingState.isPaired } }

    private func startObservingEngine() {
        let session = session
        Task { [weak self] in
            await session.setEventObserver { [weak self] events in
                self?.handle(events: events)
            }
        }
    }

    // MARK: - DeviceManager odds and ends

    // The driver raises alarms as history and status, not as LoopKit alerts,
    // so there is nothing to acknowledge on the device.
    public func acknowledgeAlert(alertIdentifier _: Alert.AlertIdentifier) async throws {}

    public var pluginIdentifier: String { Self.pluginIdentifier }

    /// No contact since the last sync deadline.
    public var inSignalLoss: Bool { lock.withLock { state.lastSync } == nil }

    /// A pump this manager cannot command: not paired, or the engine rejected
    /// its key.
    public var isInoperable: Bool {
        switch lock.withLock({ pairingState }) {
        case .paired: return false
        default: return true
        }
    }

    public func getSoundBaseURL() -> URL? { nil }
    public func getSounds() -> [Alert.Sound] { [] }

    // MARK: - The device grid

    /// What the connected device accepts, or — until one has answered — what
    /// the driver says the family is built for.
    public var supportedBolusVolumes: [Double] {
        guard let bounds = lock.withLock({ limits?.bolus }) else {
            return DeviceGrid.bolusVolumes(nominalBolus)
        }
        return DeviceGrid.bolusVolumes(bounds)
    }

    // With no driver linked, or one that declares no family figures, these
    // stand in.
    private var nominalBolus: NominalBoundsInsulin {
        driverInfo?.nominal.limits.bolus
            ?? NominalBoundsInsulin(min: 100, max: 25_000, tiers: [TierInsulin(from: 0, step: 100)])
    }

    private var nominalBasal: NominalBoundsBasalRate {
        driverInfo?.nominal.limits.basal
            ?? NominalBoundsBasalRate(min: 10, max: 15_000, tiers: [TierBasalRate(from: 0, step: 10)])
    }

    /// The family's rate grid with the undeliverable bottom already gone, for
    /// the moments before a device has answered.
    private var nominalBasalRates: [Double] {
        let smallestBolus = UInt64(nominalBolus.min)
        guard smallestBolus > 0, Self.loopTempBasalWindow > 0 else {
            return DeviceGrid.basalRates(nominalBasal)
        }
        let floor = smallestBolus * 3600 / Self.loopTempBasalWindow
        return DeviceGrid.basalRates(nominalBasal).filter { rate in
            rate == 0 || TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: rate)) >= UInt32(floor)
        }
    }

    public var supportedMaximumBolusVolumes: [Double] { supportedBolusVolumes }

    /// The rates Loop may choose from — every rate on the device's grid that
    /// the device will actually accept as a temp basal.
    public var supportedBasalRates: [Double] {
        guard let limits = lock.withLock({ self.limits }) else { return nominalBasalRates }
        return boundsBasalRateValues(bounds: limits.basal)
            .filter { milliunitsPerHour in
                limitsAllowTempBasal(
                    limits: limits,
                    rate: .absolute(milliunitsPerHour: milliunitsPerHour),
                    seconds: Self.loopTempBasalWindow
                )
            }
            .map(TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour:))
    }

    /// The device's own rate grid, unfiltered.
    public var supportedScheduledBasalRates: [Double] {
        guard let limits = lock.withLock({ self.limits }) else { return DeviceGrid.basalRates(nominalBasal) }
        return DeviceGrid.basalRates(limits.basal)
    }

    /// The window Loop sets every temp basal over.
    static let loopTempBasalWindow: UInt64 = 30 * 60

    /// `Bounds::floor`, which is the rule for Trio and Loop. Never `nearest`:
    /// that is AAPS, and it can round *up*.
    public func roundToSupportedBolusVolume(units: Double) -> Double {
        guard let bounds = lock.withLock({ limits?.bolus }) else {
            return DeviceGrid.bolusVolumes(nominalBolus).filter { $0 <= units }.max() ?? 0
        }
        let requested = TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: units))
        guard let floored = DeviceGrid.bolus(flooring: requested, in: bounds) else { return 0 }
        return TrioInsulin.loopKitUnits(milliunits: floored)
    }

    public func roundToSupportedBasalRate(unitsPerHour: Double) -> Double {
        guard let bounds = lock.withLock({ limits?.basal }) else {
            return nominalBasalRates.filter { $0 <= unitsPerHour }.max() ?? 0
        }
        let requested = TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: unitsPerHour))
        guard let floored = DeviceGrid.basalRate(flooring: requested, in: bounds) else { return 0 }
        return TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour: floored)
    }

    public var maximumBasalScheduleEntryCount: Int {
        lock.withLock { capabilities.map { Int($0.maxProfileSegments) } } ?? TrioPumpAdapterDefaults
            .maximumBasalScheduleEntryCount
    }

    public var minimumBasalScheduleEntryDuration: TimeInterval {
        lock.withLock { capabilities.map { TimeInterval($0.minSegmentSeconds) } } ?? TrioPumpAdapterDefaults
            .minimumBasalScheduleEntryDuration
    }

    public var pumpReservoirCapacity: Double {
        guard let capacity = lock.withLock({ state.reservoirCapacityMilliunits ?? capabilities?
                .reservoirCapacityMilliunits })
        else { return TrioPumpAdapterDefaults.reservoirCapacityUnits }
        return TrioInsulin.loopKitUnits(milliunits: capacity)
    }

    /// The driver reports scheduled basal only through history, and
    /// `HistoryEvent` has no "basal profile start" record, so Trio infers
    /// scheduled delivery from the schedule itself.
    public var pumpRecordsBasalProfileStartEvents: Bool { false }

    public var lastSync: Date? { lock.withLock { state.lastSync } }

    public var status: PumpManagerStatus { lock.withLock { cachedStatus } }

    // Onboarding asks before a pump exists, so these are the fallbacks and
    // cannot be anything else: `Limits` comes from the device.
    public static var onboardingMaximumBasalScheduleEntryCount: Int {
        TrioPumpAdapterDefaults.maximumBasalScheduleEntryCount
    }

    public static var onboardingSupportedBasalRates: [Double] { TrioPumpAdapterDefaults.basalRates }
    public static var onboardingSupportedBolusVolumes: [Double] { TrioPumpAdapterDefaults.bolusVolumes }
    public static var onboardingSupportedMaximumBolusVolumes: [Double] {
        TrioPumpAdapterDefaults.maximumBolusVolumes
    }

    // MARK: - Status observers

    public func addStatusObserver(_ observer: PumpManagerStatusObserver, queue: DispatchQueue) {
        lock.withLock {
            statusObservers.removeAll { $0.observer == nil }
            statusObservers.append(StatusObserver(observer: observer, queue: queue))
        }
    }

    public func removeStatusObserver(_ observer: PumpManagerStatusObserver) {
        lock.withLock {
            statusObservers.removeAll { $0.observer === observer || $0.observer == nil }
        }
    }

    // MARK: - Heartbeat

    /// The host runs no heartbeat of its own: guideline 07 leaves reconnect
    /// and keep-alive policy to the host runtime, and `PumpHost` does not
    /// reconnect yet (`PumpHostKit` README, "What is still missing", item 4).
    public func setMustProvideBLEHeartbeat(_: Bool) {}

    public func createBolusProgressReporter(reportingOn dispatchQueue: DispatchQueue) -> DoseProgressReporter? {
        lock.withLock {
            let reporter = progressReporter ?? TrioDoseProgressReporter(queue: dispatchQueue)
            progressReporter = reporter
            return reporter
        }
    }

    /// No field in `DriverInfo`, `Limits` or `Capabilities` carries delivery
    /// speed, so this is a constant and is marked as one: 1 U per 30 s,
    /// slower than any pump this targets, so an estimate is never short.
    public func estimatedDuration(toBolus units: Double) -> TimeInterval {
        max(0, units) * 30
    }

    public func prepareForDeactivation(_ completion: @escaping (Error?) -> Void) {
        let completion = UncheckedSendable(completion)
        let session = session
        Task {
            // Stop delivery first; this LoopKit has no deactivation callback
            // to make afterwards.
            await session.stop()
            completion.value(nil)
        }
    }
}

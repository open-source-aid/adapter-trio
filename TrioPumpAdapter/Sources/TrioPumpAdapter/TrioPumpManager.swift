import Foundation
import HealthKit
@preconcurrency import LoopKit
import PumpHostKit
import YpsoKitUI
import YpsoKit

/// Trio's `PumpManager`, driving a `PumpHost`.
///
/// This is the third piece of guideline 13: the bindings are the model, the
/// host runtime performs the actions, and this is the only piece allowed to
/// know about the app.
///
/// ## Delivery is off, and says so
///
/// Guideline 13's migration path is status and history first, delivery after a
/// pilot, and the bindings implement that as a Cargo feature. On a build
/// without `delivery`, the driver's `commands` list has no bolus, no temp
/// basal and no profile write, and `PumpHost` refuses them before the engine
/// sees them. This adapter checks the same list *first*, so such a call comes
/// back as `PumpManagerError.configuration(TrioPumpAdapterError.notBuilt)` —
/// a sentence a screen can show — rather than as a thrown host violation or,
/// far worse, a silent success. `DeliveryCapability` is the whole of that
/// check and it reads the driver, never a constant in this file.
///
/// ## An unpaired pump is a state, not a failure
///
/// A fresh install has no session, and that is where it lives until the user
/// imports a pairing or runs one — `pairPump()`, which is `Command.pair`. It
/// is reported as `PumpPairingState` and as `isOnboarded == false`, and
/// nothing here fabricates a session to get past it.
///
/// ## Threading
///
/// See `PumpHostSession` for the bridge between this protocol and the actor.
/// In this type the rule is: everything LoopKit reads synchronously comes from
/// `lock`-guarded fields, and everything that touches the engine goes through
/// `session` inside a `Task`. The two never swap roles.
public final class TrioPumpManager: PumpManager, @unchecked Sendable {
    // MARK: - Identity

    /// Stable across releases: `DeviceCatalog` keys persisted pump state on it.
    public static var pluginIdentifier: String { "OpenSourceAidPump" }

    /// The `os_log` subsystem the host transcript goes to. Trio's log export
    /// collects it under this pump's plugin identifier.
    public static let logSubsystem = "org.opensourceaid.pumphost"

    /// Where the transcript lands on disk, beside the app's own logs. Pairing
    /// runs before any delegate exists, so a file is the only sink that is
    /// there for every flow.
    public static let transcriptURL: URL = FileManager.default
        .urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("logs/pumphost.log")

    /// Everywhere the transcript goes: the system log, a file beside the app's
    /// own logs, and — once there is a delegate — LoopKit's device log.
    static let hostLog: @Sendable (String) -> Void = { [
        osLog = TranscriptLog.sink(subsystem: logSubsystem),
        file = TranscriptLog.fileSink(at: transcriptURL)
    ] line in
        osLog(line)
        file(line)
        deviceLogSink?(line)
    }

    /// Second home for the host transcript, beside `os_log`: LoopKit's device
    /// log, which the app persists and exports. The session is built by a
    /// static, so the instance that owns it registers itself here.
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
    /// The device's own grid, once it has reported one. Nil until then.
    var limits: Limits?
    var capabilities: Capabilities?
    weak var delegate: PumpManagerDelegate?
    var statusObservers: [StatusObserver] = []
    var progressReporter: TrioDoseProgressReporter?

    // The setup screens' half of `YpsoPumpUIDriver`. See
    // `UIDriver/PumpSetupEnvironment.swift`: everything in it happens before
    // there is an engine to drive, so it is not reached through the session.
    var environment: any PumpSetupEnvironment
    /// Where the engine last said it was. Kept beside `pairingState` because
    /// `YpsoPumpSnapshot` renders the engine's own value, not this adapter's
    /// reading of it.
    var engineState: EngineState = .loading
    /// The last `PumpStatus` the pump reported, as reported. The settings
    /// screen shows this; `cachedStatus` is LoopKit's translation of it, and
    /// the two are not interchangeable.
    var lastPumpStatus: PumpStatus?
    /// The pump's own basal rate, as last written to the log. Kept only so
    /// the rate is logged when it changes rather than on every status read.
    var loggedPumpBasalMilliunitsPerHour: UInt32??
    /// When the host last got an answer out of the pump.
    var lastCommunication: Date?
    var snapshotContinuations: [UUID: AsyncStream<YpsoPumpSnapshot>.Continuation] = [:]
    /// What the *stored* session says, when that has changed under a running
    /// engine.
    ///
    /// An engine loads its slots once, at `start()`, and there is no reload on
    /// it. Both `unpair()` and a confirmed import change `Slot.session`
    /// underneath one that has already settled, so from then until the manager
    /// is rebuilt the live engine's own state is no longer the truth about
    /// this pump — a relaunch will find the stored one. Nil means the engine
    /// is the authority, which is the normal case.
    ///
    /// Neither value is a guess. `unpair()` erased the slot; `SessionImport`
    /// returns successfully only after a *fresh* engine came up `.paired` on
    /// exactly those bytes, and throws otherwise.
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
    // `pumpManagerOnboarding(didCreatePumpManager:)`, and the setup flow sends
    // that *after* a pairing has been imported. The manager that does the
    // scanning, the bonding and the import itself — the one
    // `TrioPumpUICoordinator` builds with `TrioPumpManager(rawState: [:])` —
    // is one the app has never seen, so there is no call site on which it
    // could be handed a `setupEnvironment`. Without one it answers through
    // `UnconfiguredSetupEnvironment`, onboarding can never finish, and the
    // injection in `pumpManager.didSet` can never fire.
    //
    // So the app registers *how to build one*, once, and every manager asks
    // for its own on the way up.
    //
    // ## Why a factory and not the other two shapes
    //
    // * **A parameter on the setup entry point.** There is no entry point to
    //   put it on: setup starts at `PumpManagerUI.setupViewController`, whose
    //   signature is LoopKit's, and Trio reaches it through
    //   `pumpManagersByIdentifier` — nothing app-side ever calls it directly.
    // * **A stored environment.** One instance, built at launch, shared by
    //   every manager. `LiveYpsoSetupEnvironment` builds a
    //   `CBCentralManager` in its initialiser, so storing one means raising
    //   the Bluetooth permission prompt at app launch, for a pump the user
    //   may never add. It also cannot be keyed on anything about the manager.
    // * **A factory**, which is this. It is called when a manager is built,
    //   not when it is registered, and it is handed the one thing the
    //   environment must agree with the manager about: the keychain namespace
    //   (see `TrioPumpManagerState.storageNamespace`). An app that wants a
    //   single shared environment can still return one from the closure.
    //
    // Nothing registered means nothing is pretended: the seam stays
    // `UnconfiguredSetupEnvironment`, whose `driverInfo` is nil and whose scan
    // screen says this build cannot talk to this pump. The factory may also
    // return nil — "this build has no driver linked" — and the answer is the
    // same unconfigured seam.
    private static let environmentFactoryLock = NSLock()
    private nonisolated(unsafe) static var environmentFactory: (@Sendable (String) -> (any PumpSetupEnvironment)?)?

    /// Teach every manager built from here on how to get the setup half of
    /// its UI seam.
    ///
    /// - Parameter factory: given the manager's keychain namespace, the
    ///   environment to drive setup with — or nil when this build cannot
    ///   build one. Passing nil for the factory itself unregisters.
    public static func registerSetupEnvironmentFactory(
        _ factory: (@Sendable (String) -> (any PumpSetupEnvironment)?)?
    ) {
        environmentFactoryLock.withLock { environmentFactory = factory }
    }

    /// Where the pump screen reads and writes the app's basal-fallback count.
    ///
    /// The count is the app's setting — it decides what the loop does when
    /// the algorithm returns nothing, which is no concern of a pump driver.
    /// The screen that shows it is the pump's, so the app lends the adapter
    /// a way in and out rather than the adapter keeping a copy that could
    /// drift from the one the loop actually reads.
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
    /// is no factory or it declined. Never a stand-in: the caller falls back
    /// to `UnconfiguredSetupEnvironment`, which refuses honestly.
    public static func makeSetupEnvironment(namespace: String) -> (any PumpSetupEnvironment)? {
        let factory = environmentFactoryLock.withLock { environmentFactory }
        return factory?(namespace)
    }

    // MARK: - Construction

    /// The designated initialiser. The session is injected so the same manager
    /// runs over CoreBluetooth in the app and over `HostServices.inProcess`
    /// in a test, with no radio and no second code path.
    /// - Parameter environment: the setup screens' half of the UI seam. When
    ///   it is not given, the app's registered factory is asked for one — see
    ///   `registerSetupEnvironmentFactory`, which is how the manager the setup
    ///   flow builds for itself gets an environment at all. With no factory
    ///   registered, or one that declines, the seam refuses everything,
    ///   honestly — see `UnconfiguredSetupEnvironment` — because scanning,
    ///   bonding and importing need a radio, a keychain and the app's own
    ///   transfer format, and none of those can be conjured from a
    ///   `DriverInfo`.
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
    ///
    /// Returns nil when the driver is not linked into this build of the
    /// bindings: a manager with no engine is worse than no manager, because
    /// Trio would show a paired pump that can never answer.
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
    /// nothing else. It does not change for the life of the pairing; see
    /// `TrioPumpManagerState.storageNamespace`.
    public var storageNamespace: String { lock.withLock { state.storageNamespace } }

    /// The history sync running right now, if one is. Walking a pump's whole
    /// record takes minutes, so the app shows that it is happening rather
    /// than leaving a screen that looks stalled.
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
    ///
    /// A bolus that is stopped ends with an outcome of "unknown", because the
    /// engine cannot say what came out. That is correct, but it is not news:
    /// the user asked for it. Treating it as an interrupted link raises an
    /// alarm about a working pump for something that just worked.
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

    /// The choices offered in the pump's settings. Five seconds is the floor:
    /// below it the link spends its whole life answering, and the pump's own
    /// battery pays for it.
    public static let statusRefreshChoices: [TimeInterval] = [5, 10, 30, 60, 300]

    public struct HistorySyncState: Sendable, Equatable {
        public let startedAt: Date
        public let steps: Int
    }

    /// Wait for the background history walk.
    ///
    /// `ensureCurrentPumpData` answers as soon as the status is in and starts
    /// the walk a moment later, so a caller that needs the walk's result — a
    /// test asserting on what was reported — waits both for it to begin and
    /// for it to finish. Gives up at `deadline` so a sync that never starts
    /// one does not hang the caller.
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
    /// and CryptoKit. Not used by any test — tests pass their own session.
    /// Whether this build carries insulin delivery, for callers that have no
    /// manager yet — the device picker's sub-line, above all. Read from the
    /// driver's own declaration, never from a constant beside it.
    public static var deliveryIsBuiltIn: Bool { DeliveryCapability.isBuiltIntoThisBuild }

    public static func makeDefaultSession(state: TrioPumpManagerState) throws -> PumpHostSession {
        let handle = try YpsoDriver.require()
        let info = handle.info()
        guard let variant = info.variants.first(where: { $0.id == state.variantId }) ?? info.variants.first else {
            throw TrioPumpAdapterError.driverNotLinked
        }
        // Not the serial: setup writes a session before any serial is known,
        // and a namespace that changed when the serial arrived would leave
        // the pairing that was just imported in a store nothing reads again.
        // See `TrioPumpManagerState.storageNamespace`.
        let namespace = state.storageNamespace
        // Handed back so a relaunch connects straight away. Without it the
        // first command of every launch races a scan and fails.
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
            resendable: YpsoDriver.resendableCharacteristics(in: info)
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

    /// Start the host loop and let the engine settle. Until this runs, the
    /// pairing state is `.loading`.
    public func start() {
        Self.deviceLogSink = { [weak self] line in self?.log(level: 1, line: line) }
        let session = session
        Task { [weak self] in
            // Live events, as the engine reports them. Without this the only
            // time anything is applied is when a command ends — so a bolus
            // replays its whole progress, from zero back up, after it has
            // already finished.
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
    ///
    /// Trio asks once every five minutes, which is its loop, not a pump's
    /// rhythm: a bolus started on the pump, a suspension cleared by hand or a
    /// cartridge change would all stay invisible for minutes. The driver
    /// declares no notify characteristic — it polls `GetSystemStatus` and
    /// `GetBolusStatus` — so polling is the only way to see any of it sooner.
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

    /// One status read, applied. Shares the FIFO gate with everything else,
    /// so it waits behind a lot of history rather than cutting into it.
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
    ///
    /// CoreBluetooth never exposes a hardware MAC and will only connect to a
    /// peripheral it has seen, so an address that came from a pairing record
    /// names nothing it can reach. The driver is the only layer that can read
    /// a device's identity out of an advertisement, and it reports it as
    /// `DriverMatch.address`; this compares the two addresses and binds,
    /// without knowing how either was derived. Redone every launch, because
    /// the binding lives in the transport and each launch builds a new one.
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
        // cannot see it. Ask for the live connections first: it is immediate,
        // and it is the only thing that works after a relaunch that left the
        // link up.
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

    /// No contact since the last sync deadline. The host loop is the only
    /// thing that talks to the pump, so this is what it last managed.
    public var inSignalLoss: Bool { lock.withLock { state.lastSync } == nil }

    /// A pump this manager cannot command: not paired, or the engine rejected
    /// its key. Both are states a user has to resolve.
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
    ///
    /// The fallback matters more than it looks. Trio samples this once, when
    /// the pump manager is set, which is before any device has been reached:
    /// a fallback that offers a finer step than the pump has is written into
    /// the dosing preferences and stays there, and every dose the loop then
    /// asks for off that step is refused here.
    public var supportedBolusVolumes: [Double] {
        guard let bounds = lock.withLock({ limits?.bolus }) else {
            return DeviceGrid.bolusVolumes(nominalBolus)
        }
        return DeviceGrid.bolusVolumes(bounds)
    }

    // With no driver linked, or one that declares no family figures, these
    // stand in. They carry a tier each: bounds with none describe no values
    // at all, and an empty grid is worse than a coarse one — Loop reads it as
    // "this pump has no rates" and stops flooring against it.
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
    ///
    /// Loop reads the grid whenever it likes, including in the seconds after
    /// a launch, and a rate it takes from an unfiltered one is refused the
    /// moment it is commanded — the cycle fails and the pump keeps whatever
    /// it was doing. The floor is arithmetic on what the family declares: an
    /// emulated rate is delivered as a bolus of rate × window, so the
    /// smallest deliverable rate is the smallest bolus spread over Loop's
    /// window. Nothing about the device is assumed beyond its own numbers.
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
    ///
    /// The two are not the same. A pump with no native absolute temp basal
    /// has one emulated for it, and an emulation has a floor of its own: too
    /// small a rate over Loop's window comes to less insulin than the pump
    /// can meter out, and the command is refused. Offering such a rate makes
    /// Loop ask for it, the adapter refuse it, and the whole cycle fail —
    /// leaving the pump on its schedule, which is *more* insulin than the
    /// near-zero rate that was asked for. Whether a rate is deliverable is
    /// the driver's judgement (`limitsAllowTempBasal`), asked here over
    /// Loop's own 30-minute window; nothing about it is decided in Swift.
    /// Filtered in milliunits, converted once at the end. Asking the question
    /// in `Double` and converting back loses rates: 230 mU/h is 0.23 U/h,
    /// which has no exact `Double`, and the value that comes back is 229 —
    /// off the device's own 10 mU grid, so the device disowns a rate it
    /// accepts. Everything below the boundary with LoopKit stays integer.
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
    ///
    /// A scheduled rate is delivered by the pump itself, not by the emulation
    /// that stands in for a temp basal, so the emulation's floor does not
    /// apply to it. A pump that holds 0.05 U/h in its schedule should be
    /// allowed to, even where a temp basal of 0.05 U/h could not be made.
    public var supportedScheduledBasalRates: [Double] {
        guard let limits = lock.withLock({ self.limits }) else { return DeviceGrid.basalRates(nominalBasal) }
        return DeviceGrid.basalRates(limits.basal)
    }

    /// The window Loop sets every temp basal over. It is what makes a rate
    /// deliverable or not, so the grid is published for this window.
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
    /// Saying so here is better than pretending to schedule one.
    public func setMustProvideBLEHeartbeat(_: Bool) {}

    public func createBolusProgressReporter(reportingOn dispatchQueue: DispatchQueue) -> DoseProgressReporter? {
        lock.withLock {
            let reporter = progressReporter ?? TrioDoseProgressReporter(queue: dispatchQueue)
            progressReporter = reporter
            return reporter
        }
    }

    /// No field in `DriverInfo`, `Limits` or `Capabilities` carries delivery
    /// speed, so this is a constant and is marked as one: 1 U per 30 s, slower
    /// than any pump this targets, so an estimate is never short.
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

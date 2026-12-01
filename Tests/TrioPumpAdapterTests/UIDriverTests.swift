import Foundation
import PumpHostKit
import XCTest
import YpsoKitUI
@testable import TrioPumpAdapter

/// The seam, from the adapter's side.
///
/// `YpsoKitUI` tests the screens against `PreviewYpsoPump`; these test the
/// conformance that ships, against a scripted engine and a recording
/// environment. Three things they are here to pin:
///
/// 1. every seam member actually reaches something — the session for the
///    engine's half, the environment for the setup half;
/// 2. an import refusal arrives at the screen **unwrapped**, because the
///    screen renders that error's own sentence and nothing else;
/// 3. a pump with no pairing and a build without the `delivery` feature are
///    both *reported*, not faked and not a crash.
@MainActor
final class UIDriverTests: XCTestCase {
    // MARK: - Every member reaches something

    func testSeamMembersReachTheEnvironment() async throws {
        let environment = RecordingSetupEnvironment()
        let rig = TestRig(environment: environment)
        await rig.settle()
        let pump: any YpsoPumpUIDriver = rig.manager

        XCTAssertEqual(pump.driverInfo?.id, "recording")

        var found: [DiscoveredPump] = []
        for await discovered in pump.discoveredPumps() { found.append(discovered) }
        XCTAssertEqual(found.count, 1, "the stream is the environment's, unfiltered by the manager")

        await pump.stopDiscovery()
        try await pump.select(RecordingSetupEnvironment.pump)
        _ = await pump.bondingState
        for await _ in pump.bondingStates() {}
        await pump.beginBonding()
        _ = try? await pump.importSession(from: .file(URL(fileURLWithPath: "/dev/null")))
        _ = try? await pump.inspectServerKeyLink(URL(string: "pendora://session")!)
        _ = try? await pump.importServerKey(from: URL(string: "pendora://session")!)
        _ = await pump.keyProtection

        XCTAssertEqual(
            environment.calls,
            ["discoveredPumps", "stopDiscovery", "select", "bondingState", "bondingStates",
             "beginBonding", "importSession", "inspectServerKeyLink", "importServerKey", "keyProtection"]
        )
    }

    /// A link the app took before any setup screen existed reaches the flow
    /// through the manager, unchanged, and exactly once.
    func testAWaitingLinkIsForwardedFromTheEnvironmentAndClaimedOnce() async throws {
        let link = URL(string: "pendora://session?d=AAAA&k=BBBB")!
        let environment = RecordingSetupEnvironment(waitingLink: link)
        let rig = TestRig(environment: environment)
        await rig.settle()
        let pump: any YpsoPumpUIDriver = rig.manager

        let first = await pump.claimWaitingLink()
        let second = await pump.claimWaitingLink()

        XCTAssertEqual(first, link, "the manager forwards the link it was given, unchanged")
        XCTAssertNil(second, "claiming is destructive: one link reaches one flow once")
        XCTAssertEqual(environment.calls.filter { $0 == "claimWaitingLink" }.count, 2)
    }

    /// With no link held, the answer is nil rather than something invented.
    func testNoWaitingLinkIsNoLink() async throws {
        let rig = TestRig(environment: RecordingSetupEnvironment())
        await rig.settle()

        let claimed = await rig.manager.claimWaitingLink()

        XCTAssertNil(claimed)
    }

    func testSelectIsRememberedInStateThatSurvivesARelaunch() async throws {
        let environment = RecordingSetupEnvironment()
        let rig = TestRig(environment: environment)
        await rig.settle()

        try await rig.manager.select(RecordingSetupEnvironment.pump)

        XCTAssertEqual(
            rig.manager.rawState["pumpAddress"] as? Data,
            RecordingSetupEnvironment.derivedAddress,
            "the driver's address is kept over the advertised one"
        )
        XCTAssertEqual(rig.manager.rawState["variantId"] as? String, "ypsopump")
    }

    func testSnapshotAndUnpairReachTheSession() async throws {
        let rig = TestRig(engineState: .paired)
        await rig.settle()
        // Written the way an import writes it, so the erase has something to
        // erase. Not a session: six bytes that are not a secret.
        try await rig.store.store(Data(repeating: 0x5A, count: 6), slot: .session, class: .secret)

        let before = await rig.manager.snapshot()
        XCTAssertEqual(before.engineState, .paired, "the snapshot is the engine's state, read through the session")

        try await rig.manager.unpair()

        let erased = try await rig.store.load(slot: .session)
        XCTAssertNil(erased, "unpair erases Slot.session")
        let after = await rig.manager.snapshot()
        XCTAssertEqual(after.engineState, .unpaired)
        XCTAssertNil(after.serial)
        XCTAssertFalse(after.isPaired)
    }

    /// The live engine loaded its slots before the import and cannot see it.
    /// What `SessionImport` confirmed is what gets reported.
    func testAConfirmedImportIsReportedAsPaired() async throws {
        let environment = RecordingSetupEnvironment()
        let rig = TestRig(engineState: .unpaired, environment: environment)
        await rig.settle()
        let before = await rig.manager.snapshot().engineState
        XCTAssertEqual(before, .unpaired)

        _ = try await rig.manager.importSession(from: .file(URL(fileURLWithPath: "/dev/null")))

        let after = await rig.manager.snapshot()
        XCTAssertEqual(after.engineState, .paired)
        XCTAssertEqual(after.serial, 10_045_678)
        XCTAssertTrue(rig.manager.isOnboarded)
    }

    func testImportingAPairingAfterUnpairReportsTheEngineAgain() async throws {
        let environment = RecordingSetupEnvironment()
        let rig = TestRig(engineState: .paired, environment: environment)
        await rig.settle()

        try await rig.manager.unpair()
        let afterUnpair = await rig.manager.snapshot().engineState
        XCTAssertEqual(afterUnpair, .unpaired)

        _ = try await rig.manager.importSession(from: .file(URL(fileURLWithPath: "/dev/null")))
        let afterImport = await rig.manager.snapshot().engineState

        XCTAssertEqual(
            afterImport,
            .paired,
            "the latch unpair set is lifted by an import, not left on for the life of the manager"
        )
    }

    // MARK: - The snapshot is what the pump said, and nothing else

    func testSnapshotCarriesTheStatusThePumpReported() async throws {
        let rig = TestRig()
        await rig.settle()
        rig.reportDeviceInfo()
        rig.manager.apply(pumpStatus: Self.status)

        let snapshot = await rig.manager.snapshot()
        XCTAssertEqual(snapshot.status, Self.status, "reported as reported, not re-derived from LoopKit's copy")
        XCTAssertNil(snapshot.serial, "TEST0001 is not a number, and nothing here invents one for it")
        XCTAssertNotNil(snapshot.lastCommunication)
    }

    func testSnapshotCarriesANumericSerialWhenThePumpHasOne() async {
        let rig = TestRig(state: TrioPumpManagerState(pumpSerial: "10045678"))
        await rig.settle()
        let snapshot = await rig.manager.snapshot()
        XCTAssertEqual(snapshot.serial, 10_045_678)
    }

    func testSnapshotUpdatesYieldWhenThePumpSaysSomething() async throws {
        let rig = TestRig()
        await rig.settle()

        var iterator = rig.manager.snapshotUpdates().makeAsyncIterator()
        _ = await iterator.next() // the value on subscribing

        rig.manager.apply(pumpStatus: Self.status)
        let updated = await iterator.next()

        XCTAssertEqual(updated?.status, Self.status)
    }

    // MARK: - A refusal arrives unwrapped

    func testSessionImportErrorArrivesUnwrapped() async {
        let environment = RecordingSetupEnvironment(sessionResult: .failure(SessionImportError.corrupt))
        let rig = TestRig(environment: environment)
        await rig.settle()

        do {
            _ = try await rig.manager.importSession(from: .link(URL(string: "trio://pump-session")!))
            XCTFail("a corrupt pairing must be refused")
        } catch {
            // Unwrapped: the screen shows `description` and nothing else, and
            // `RefusalText` only lets the host's own types speak.
            XCTAssertEqual(error as? SessionImportError, .corrupt)
            XCTAssertEqual(refusalText(for: error), SessionImportError.corrupt.description)
        }
    }

    func testServerKeyImportErrorArrivesUnwrapped() async {
        let environment = RecordingSetupEnvironment(
            serverKeyResult: .failure(ServerKeyImportError.noKeyForThisPump)
        )
        let rig = TestRig(environment: environment)
        await rig.settle()

        do {
            _ = try await rig.manager.importServerKey(from: URL(string: "pendora://session")!)
            XCTFail("a bundle with no key for this pump must be refused")
        } catch {
            XCTAssertEqual(error as? ServerKeyImportError, .noKeyForThisPump)
            XCTAssertEqual(refusalText(for: error), ServerKeyImportError.noKeyForThisPump.description)
        }
    }

    /// Importing a server key is the step *before* pairing. It must not leave
    /// the pump looking paired.
    func testImportingAServerKeyDoesNotPairThePump() async throws {
        let environment = RecordingSetupEnvironment()
        let rig = TestRig(engineState: .unpaired, environment: environment)
        await rig.settle()

        _ = try await rig.manager.importServerKey(from: URL(string: "pendora://session")!)

        let snapshot = await rig.manager.snapshot()
        XCTAssertEqual(snapshot.engineState, .unpaired)
        XCTAssertFalse(rig.manager.isOnboarded)
    }

    // MARK: - The two states that must be reported rather than faked

    func testAnUnpairedPumpIsReportedAsUnpaired() async {
        let rig = TestRig(engineState: .unpaired)
        await rig.settle()

        let snapshot = await rig.manager.snapshot()
        XCTAssertEqual(snapshot.engineState, .unpaired, "not .loading, and not an invented .paired")
        XCTAssertFalse(snapshot.isPaired)
        XCTAssertNil(snapshot.status, "no status is better than a fabricated one")
        XCTAssertEqual(rig.manager.statusNotice, .notPaired(PumpPairingState.unpaired.localizedDescription))
    }

    func testADeliveryOffBuildIsReportedAsReadOnly() async {
        let rig = TestRig(delivery: false, engineState: .paired)
        await rig.settle()

        XCTAssertFalse(rig.manager.deliveryCapability.canDeliver)
        XCTAssertTrue(rig.manager.deliveryCapability.canStop, "stopping survives a build without delivery")
        XCTAssertEqual(rig.manager.statusNotice, .readOnly)
    }

    func testAPairedDeliveringBuildHasNothingToSay() async {
        let rig = TestRig(delivery: true, engineState: .paired)
        await rig.settle()
        XCTAssertEqual(rig.manager.statusNotice, .none)
    }

    func testUncertainDeliveryOutranksReadOnly() async {
        let rig = TestRig(delivery: false, engineState: .paired)
        await rig.settle()
        rig.manager.record(.uncertain)
        XCTAssertEqual(rig.manager.statusNotice, .deliveryUncertain)
    }

    // MARK: - The manager the setup flow builds for itself

    /// `TrioPumpUICoordinator` builds its manager with
    /// `TrioPumpManager(rawState: [:])`, and Trio does not hear about that
    /// manager until a pairing has already been imported into it. The
    /// registered factory is the only way an environment can reach it, so it
    /// has to reach it on the way up.
    func testAManagerBuiltTheWayTheSetupFlowBuildsItGetsTheRegisteredEnvironment() async {
        let environment = RecordingSetupEnvironment()
        TrioPumpManager.registerSetupEnvironmentFactory { _ in environment }
        defer { TrioPumpManager.registerSetupEnvironmentFactory(nil) }

        // Built exactly as the coordinator builds it: no environment passed,
        // because there is no call site on which one could be.
        let rig = TestRig(state: TrioPumpManagerState(rawState: [:]))
        await rig.settle()

        XCTAssertEqual(
            rig.manager.driverInfo?.id,
            "recording",
            "the seam is the app's, not UnconfiguredSetupEnvironment's"
        )
    }

    /// The factory is handed the one thing it must agree with the manager
    /// about: where this pump's secrets are filed.
    func testTheFactoryIsGivenTheManagersOwnKeychainNamespace() async {
        let seen = Namespaces()
        TrioPumpManager.registerSetupEnvironmentFactory { namespace in
            seen.record(namespace)
            return RecordingSetupEnvironment()
        }
        defer { TrioPumpManager.registerSetupEnvironmentFactory(nil) }

        let rig = TestRig(state: TrioPumpManagerState(rawState: [:]))
        await rig.settle()

        XCTAssertEqual(seen.recorded, [rig.manager.storageNamespace])
    }

    /// Nothing registered must not look configured. The unconfigured seam is
    /// the honest answer, and it is what the scan screen reads.
    func testWithNoFactoryRegisteredTheSeamIsStillUnconfigured() async {
        TrioPumpManager.registerSetupEnvironmentFactory(nil)
        let rig = TestRig(state: TrioPumpManagerState(rawState: [:]))
        await rig.settle()
        XCTAssertNil(rig.manager.driverInfo, "nil driverInfo is how the seam says this build cannot talk to a pump")
    }

    /// A factory that declines — no driver linked into this build — is the
    /// same answer, not a half-built environment.
    func testAFactoryThatDeclinesLeavesTheSeamUnconfigured() async {
        TrioPumpManager.registerSetupEnvironmentFactory { _ in nil }
        defer { TrioPumpManager.registerSetupEnvironmentFactory(nil) }

        let rig = TestRig(state: TrioPumpManagerState(rawState: [:]))
        await rig.settle()
        XCTAssertNil(rig.manager.driverInfo)
    }

    // MARK: - The keychain namespace does not move under the pairing

    /// The bug this pins: setup writes a session while `pumpSerial` is nil,
    /// the import sets the serial, and a namespace keyed on the serial would
    /// name a different store from the next breath onwards.
    func testTheKeychainNamespaceSurvivesTheSerialArriving() async throws {
        let environment = RecordingSetupEnvironment()
        let rig = TestRig(state: TrioPumpManagerState(rawState: [:]), environment: environment)
        await rig.settle()

        let duringSetup = rig.manager.storageNamespace
        XCTAssertNil(rig.manager.rawState["pumpSerial"], "setup runs with no serial; that is the whole problem")

        _ = try await rig.manager.importSession(from: .link(URL(string: "trio://pump-session")!))

        XCTAssertEqual(rig.manager.rawState["pumpSerial"] as? String, "10045678")
        XCTAssertEqual(
            rig.manager.storageNamespace,
            duringSetup,
            "the session was written here; it has to still be read from here"
        )
    }

    /// And it survives the relaunch, which is when a *new* session is built
    /// from `rawState` and has to find what setup wrote.
    func testTheNamespaceIsCarriedInRawStateAcrossARelaunch() {
        var state = TrioPumpManagerState(rawState: [:])
        let duringSetup = state.storageNamespace
        state.pumpSerial = "10045678"

        let restored = TrioPumpManagerState(rawState: state.rawValue)

        XCTAssertEqual(restored.storageNamespace, duringSetup)
        XCTAssertNotEqual(restored.storageNamespace, "10045678")
        XCTAssertNotEqual(restored.storageNamespace, "unpaired")
    }

    /// Two pumps are two managers, each built from an empty `rawState`, so
    /// neither can read the other's slots — including the monotonic ones,
    /// where a shared counter would be a nonce reuse waiting to happen.
    func testTwoPumpsOnOnePhoneGetDifferentNamespaces() {
        XCTAssertNotEqual(
            TrioPumpManagerState(rawState: [:]).storageNamespace,
            TrioPumpManagerState(rawState: [:]).storageNamespace
        )
    }

    /// A pairing filed under the old rule is still found: a `rawState` with a
    /// serial and no namespace reads the store it was written to, and pins it
    /// from then on.
    func testAStateStoredUnderTheOldRuleKeepsReadingItsOwnStore() {
        let legacy = TrioPumpManagerState(rawState: ["pumpSerial": "10045678"])
        XCTAssertEqual(legacy.storageNamespace, "10045678")
        XCTAssertEqual(
            TrioPumpManagerState(rawState: legacy.rawValue).storageNamespace,
            "10045678",
            "and it never moves again"
        )
    }

    /// `unpair()` erases the session; it does not move the pump to a new
    /// store. The monotonic slots are deliberately left where they are.
    func testUnpairDoesNotChangeTheNamespace() async throws {
        let rig = TestRig(engineState: .paired, state: TrioPumpManagerState(pumpSerial: "10045678"))
        await rig.settle()
        let before = rig.manager.storageNamespace

        try await rig.manager.unpair()

        XCTAssertNil(rig.manager.rawState["pumpSerial"])
        XCTAssertEqual(rig.manager.storageNamespace, before)
    }

    // MARK: - With nothing wired up at all

    func testAnUnlinkedBuildSaysSoRatherThanShowingAnEmptyList() async {
        let pump: any YpsoPumpUIDriver = UnlinkedYpsoPump()

        XCTAssertNil(pump.driverInfo, "nil is the seam's spelling of 'this build cannot talk to this pump'")

        var found: [DiscoveredPump] = []
        for await discovered in pump.discoveredPumps() { found.append(discovered) }
        XCTAssertTrue(found.isEmpty)

        let snapshot = await pump.snapshot()
        XCTAssertEqual(snapshot.engineState, .unpaired)

        do {
            _ = try await pump.importSession(from: .link(URL(string: "trio://pump-session")!))
            XCTFail("a build with no driver and no transfer format cannot import a pairing")
        } catch {
            XCTAssertEqual(error as? SessionImportError, .unknownDriver("ypso"))
        }
    }

    // MARK: - The matching is the driver's

    func testAnAdvertisementNoDriverClaimsIsNotOffered() {
        let advertisement = Advertisement(
            address: Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06]),
            name: "Not A Pump At All",
            serviceUuids: [],
            manufacturerId: nil,
            manufacturerData: Data(),
            rssi: -70
        )
        XCTAssertNil(
            DiscoveredPumpFilter.claimed(advertisement),
            "the registry in the bindings decides, and it did not claim this"
        )
    }

    func testAClaimIsKeptOnlyForTheDriverAskedFor() {
        let advertisement = Advertisement(
            address: Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06]),
            name: "YpsoPump 10045678",
            serviceUuids: [],
            manufacturerId: nil,
            manufacturerData: Data(),
            rssi: -70
        )
        XCTAssertNil(
            DiscoveredPumpFilter.claimed(advertisement, driverId: "no-such-driver"),
            "another driver's claim is not this screen's pump"
        )
    }

    private static let status = PumpStatus(
        therapy: TherapyState(mode: .running, basal: .scheduled, bolus: .idle, extended: .idle),
        batteryPercent: 72,
        reservoirMilliunits: 148_500,
        basalMilliunitsPerHour: 950,
        clockLocalSeconds: nil,
        deliveryUncertain: false,
        alarms: []
    )
}

/// What the registered factory was asked for, across the thread it is called
/// on and the one a test checks it from.
final class Namespaces: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []

    func record(_ name: String) { lock.withLock { names.append(name) } }
    var recorded: [String] { lock.withLock { names } }
}

// MARK: - A setup environment that only records

/// The non-engine half of the seam, with nothing behind it.
///
/// It answers from values handed in, exactly as `PreviewYpsoPump` does on the
/// other side of the seam, and it records the order it was called in — which
/// is how "every member reaches something" is checked without a radio, a
/// keychain or a link.
final class RecordingSetupEnvironment: PumpSetupEnvironment, @unchecked Sendable {
    static let address = Data([0xEC, 0x2A, 0xF0, 0x01, 0x02, 0x03])
    /// What the driver makes of that pump: a pairing record holds this one,
    /// and a later scan matches on it.
    static let derivedAddress = Data([0xEC, 0x2A, 0xF0, 0x00, 0xAE, 0x0E])

    static var pump: DiscoveredPump {
        DiscoveredPump(
            advertisement: Advertisement(
                address: address,
                name: "YpsoPump 10045678",
                serviceUuids: [],
                manufacturerId: nil,
                manufacturerData: Data(),
                rssi: -62
            ),
            match: DriverMatch(
                driverId: "recording",
                variant: Variant(id: "ypsopump", name: "mylife YpsoPump", nominal: nil),
                address: derivedAddress
            )
        )
    }

    private let lock = NSLock()
    private var recorded: [String] = []
    private let sessionResult: Result<ImportedSession, any Error>
    private let serverKeyResult: Result<ImportedServerKey, any Error>
    private let bonding: BondingState
    private let serverKey: ServerKeyPresence
    /// Every serial `serverKeyPresence` was asked about, so a test can say
    /// *which* `KeyRef` the adapter went looking for.
    private var serverKeyQueries: [String] = []
    /// A link an app would be holding for the setup flow, handed over once.
    private var waiting: URL?

    var calls: [String] { lock.withLock { recorded } }
    var serverKeySerials: [String] { lock.withLock { serverKeyQueries } }

    init(
        bonding: BondingState = .bonded,
        serverKey: ServerKeyPresence = .present,
        waitingLink: URL? = nil,
        sessionResult: Result<ImportedSession, any Error> = .success(
            ImportedSession(
                serial: 10_045_678,
                address: RecordingSetupEnvironment.address,
                version: 1,
                keyless: false,
                credentialCodes: [0x41],
                origin: .file
            )
        ),
        serverKeyResult: Result<ImportedServerKey, any Error> = .success(
            ImportedServerKey(serial: "10045678", slot: 3, fingerprint: "9f1c04be", protection: .memoryOnly)
        )
    ) {
        self.bonding = bonding
        self.serverKey = serverKey
        self.sessionResult = sessionResult
        self.serverKeyResult = serverKeyResult
        waiting = waitingLink
    }

    func claimWaitingLink() async -> URL? {
        record("claimWaitingLink")
        return lock.withLock {
            defer { waiting = nil }
            return waiting
        }
    }

    private func record(_ name: String) { lock.withLock { recorded.append(name) } }

    let driverInfo: DriverInfo? = DriverInfo(
        id: "recording",
        name: "Recording Pump",
        kind: .pump,
        version: "0.0.1",
        apiVersion: 1,
        protocol: "test",
        ble: BleMatch(namePrefixes: ["YpsoPump"], serviceUuids: [], manufacturerId: nil),
        gatt: [],
        variants: [Variant(id: "ypsopump", name: "mylife YpsoPump", nominal: nil)],
        commands: [],
        features: [],
        slots: [],
        nominal: TestDriver.noNominal,
        compatible: true
    )

    func discoveredPumps() -> AsyncStream<DiscoveredPump> {
        record("discoveredPumps")
        return AsyncStream { continuation in
            continuation.yield(Self.pump)
            continuation.finish()
        }
    }

    func stopDiscovery() async { record("stopDiscovery") }

    func select(_: DiscoveredPump) async throws { record("select") }

    var bondingState: BondingState {
        get async {
            record("bondingState")
            return bonding
        }
    }

    func bondingStates() -> AsyncStream<BondingState> {
        record("bondingStates")
        return AsyncStream { $0.finish() }
    }

    func beginBonding() async { record("beginBonding") }

    func importSession(from _: SessionImportSource) async throws -> ImportedSession {
        record("importSession")
        return try sessionResult.get()
    }

    func inspectServerKeyLink(_: URL) async throws -> ImportedServerKey {
        record("inspectServerKeyLink")
        return try serverKeyResult.get()
    }

    func importServerKey(from _: URL) async throws -> ImportedServerKey {
        record("importServerKey")
        return try serverKeyResult.get()
    }

    var keyProtection: HostKeyProtection {
        get async {
            record("keyProtection")
            return .memoryOnly
        }
    }

    /// Answers what it was built with, and remembers the serial it was asked
    /// about. It never creates anything — which is the whole point of the
    /// member it stands in for.
    func serverKeyPresence(forSerial serial: String) async -> ServerKeyPresence {
        lock.withLock {
            recorded.append("serverKeyPresence")
            serverKeyQueries.append(serial)
        }
        return serverKey
    }
}

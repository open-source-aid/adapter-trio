import Foundation
import PumpHostKit
import XCTest
import YpsoKitUI
@testable import TrioPumpAdapter

/// `Command.pair`, from the seam down to the radio.
///
/// Pairing is the one command in this adapter that is not delivery and is
/// still irreversible: the pump takes the new key once, resets its counters
/// and stops answering under the old one. These tests pin the two halves of
/// that.
///
/// **Before.** Nothing is sent until every precondition this app can check
/// holds. The one that matters most is the server key: the host's keystore
/// mints an agreement key on first use, so pairing against a `KeyRef` that
/// names nothing would key the pump to a secret nobody holds. A reading the
/// app cannot make is treated as a blocker, not as a maybe.
///
/// **After.** `Completed` is paired, `Refused` and `Failed` are safe to try
/// again, and `Unknown` is never retried — it releases this manager's
/// stored-pairing latch so the engine and the store are read again rather
/// than asserted.
@MainActor
final class PairingTests: XCTestCase {
    private static let address = Data([0xEC, 0x2A, 0xF0, 0x01, 0x02, 0x03])
    private static let serial = "10045678"

    /// A manager that has been through the rest of setup: a chosen pump, a
    /// stored pairing record, a filed key and a bond iOS confirmed.
    private func rig(
        engineState: EngineState = .paired,
        outcome: @escaping @Sendable ([BleResult]) -> Outcome = { _ in .completed(report: .done) },
        bonding: BondingState = .bonded,
        serverKey: ServerKeyPresence = .present,
        serial: String? = PairingTests.serial,
        address: Data? = PairingTests.address,
        storeRecord: Bool = true,
        engine: (any PumpEngine)? = nil
    ) async throws -> (rig: TestRig, environment: RecordingSetupEnvironment) {
        let environment = RecordingSetupEnvironment(bonding: bonding, serverKey: serverKey)
        let rig = TestRig(
            engineState: engineState,
            state: TrioPumpManagerState(
                pumpSerial: serial,
                pumpAddress: address,
                timeZone: TimeZone(secondsFromGMT: 0)!
            ),
            scripts: [.pair: TestDriver.script(outcome: outcome)],
            engine: engine,
            environment: environment
        )
        await rig.settle()
        if storeRecord {
            // Stands in for a pairing record. Six bytes that are not a
            // secret: `hasStoredSession()` only ever asks whether the slot is
            // empty, and nothing in this stack parses it.
            try await rig.store.store(Data(repeating: 0x5A, count: 6), slot: .session, class: .secret)
        }
        return (rig, environment)
    }

    // MARK: - A successful pair

    func testASuccessfulPairReachesPaired() async throws {
        let (rig, environment) = try await self.rig()

        let result = await rig.manager.pairPump()

        XCTAssertEqual(result, .paired)
        XCTAssertTrue(result.isPaired)
        let snapshot = await rig.manager.snapshot()
        XCTAssertEqual(snapshot.engineState, .paired)
        XCTAssertTrue(rig.manager.isOnboarded)
        XCTAssertEqual(rig.writes, 1, "the exchange went out over the radio")
        XCTAssertEqual(
            environment.serverKeySerials,
            [Self.serial],
            "the key is looked for under the serial this app stored, not one read off an advert"
        )
    }

    /// The key the engine is told to agree against is the one
    /// `ServerKeyImport` files, named the same way.
    func testTheServerKeyRefIsTheOneTheImporterFiles() {
        XCTAssertEqual(ServerKeyImport.keyRef(forSerial: Self.serial), "server.10045678")
    }

    // MARK: - Refused: nothing was sent

    func testRefusedIsReportedAsSafeToRetry() async throws {
        // A stored record the engine could not load: the slot is not empty,
        // so the precondition holds, and the engine still refuses.
        let (rig, _) = try await rig(engineState: .unpaired)

        let result = await rig.manager.pairPump()

        XCTAssertEqual(result, .refused(.notPaired))
        XCTAssertTrue(result.isSafeToRetry)
        XCTAssertEqual(rig.writes, 0, "a refusal means nothing left the phone")
    }

    func testAFailedPairIsSafeToTryAgain() async throws {
        let (rig, _) = try await rig(outcome: { _ in .failed(failure: .status(code: 0x8A)) })

        let result = await rig.manager.pairPump()

        XCTAssertEqual(result, .failed(.status(code: 0x8A)))
        XCTAssertTrue(result.isSafeToRetry, "the pump kept its old key and nothing was stored")
    }

    // MARK: - Unknown: the one that must not be repeated

    func testUnknownIsNotAutoRetriedAndLeavesTheStateToBeReRead() async throws {
        let (rig, _) = try await rig(outcome: { _ in .unknown })

        let result = await rig.manager.pairPump()

        XCTAssertEqual(result, .unresolved)
        XCTAssertFalse(result.isSafeToRetry, "the pump may already hold the new key")
        XCTAssertEqual(rig.writes, 1, "exactly one attempt — the adapter never sends a second")
        XCTAssertNil(
            rig.manager.storedPairingForTesting,
            "the latch is released: the engine and the store are the truth, not this outcome"
        )
    }

    /// A pair that never reported is uncertain, not failed. `Command.pair`
    /// delivers no insulin, so this is the rule the adapter adds for it.
    func testAPairThatNeverReportedIsUncertainRatherThanFailed() async throws {
        let silent = ScriptedEngine(state: .paired, scripts: [:])
        let run = await PumpHostSession(
            driverInfo: TestDriver.info(delivery: true),
            engine: SilentFinishEngine(inner: silent),
            services: HostServices.inProcess(device: SilentDevice()).0
        ).pair(address: Self.address, serverKey: "server.\(Self.serial)")

        XCTAssertEqual(run.result, .uncertain)
        XCTAssertFalse(run.result.isSafeToResubmit)
    }

    // MARK: - Preconditions, checked before anything is sent

    func testPairingWithoutAServerKeyIsRefusedBeforeAnythingIsSent() async throws {
        let (rig, _) = try await rig(serverKey: .absent)

        let result = await rig.manager.pairPump()

        XCTAssertEqual(result, .notAttempted(.noServerKey))
        XCTAssertEqual(rig.writes, 0)
        XCTAssertEqual(rig.bleOperations.count, 0, "not even a connect")
    }

    /// The dangerous case. A keystore that cannot be asked must not be read
    /// as "probably there": `keyAgree` would mint a key and the pump would be
    /// keyed to a secret nobody holds.
    func testAServerKeyThatCannotBeCheckedFailsClosed() async throws {
        let (rig, _) = try await rig(serverKey: .cannotTell)

        let result = await rig.manager.pairPump()

        XCTAssertEqual(result, .notAttempted(.serverKeyUnknown))
        XCTAssertEqual(rig.bleOperations.count, 0)
    }

    /// And that is also what an environment which never implemented the
    /// member answers, because the protocol's own default fails closed.
    func testTheSeamDefaultForAnUnaskableKeystoreIsCannotTell() async {
        let presence = await UnconfiguredSetupEnvironment().serverKeyPresence(forSerial: Self.serial)
        XCTAssertEqual(presence, .cannotTell)
    }

    /// A pump with no record in `Slot.session` is the first-pairing case, and
    /// the driver bootstraps it from the address alone — it derives the
    /// serial and the app password itself. Refusing here would refuse the one
    /// situation pairing exists for.
    func testPairingWithoutAPairingRecordIsTheFirstPairingAndIsAttempted() async throws {
        let (rig, _) = try await rig(storeRecord: false)

        let readiness = await rig.manager.pairingReadiness()
        XCTAssertFalse(readiness.hasPairingRecord)
        XCTAssertEqual(readiness.blockers, [], "a missing record is reported, not refused")

        let result = await rig.manager.pairPump()
        XCTAssertEqual(result, .paired)
    }

    func testPairingWithNoPumpChosenIsRefusedBeforeAnythingIsSent() async throws {
        let (rig, _) = try await rig(address: nil)

        let result = await rig.manager.pairPump()

        XCTAssertEqual(result, .notAttempted(.noPumpSelected))
        XCTAssertEqual(rig.bleOperations.count, 0)
    }

    // MARK: - Bonding

    func testPairingWhileBondingFailedIsSurfaced() async throws {
        let (rig, _) = try await rig(bonding: .failed(.notCompleted))

        let readiness = await rig.manager.pairingReadiness()
        XCTAssertEqual(readiness.blockers, [.bondingFailed(.notCompleted)])
        XCTAssertFalse(readiness.canAttempt)

        let result = await rig.manager.pairPump()
        XCTAssertEqual(result, .notAttempted(.bondingFailed(.notCompleted)))
        XCTAssertEqual(rig.bleOperations.count, 0)
    }

    /// iOS offers no way to ask whether this phone is already bonded, so
    /// `.unknown` is where a relaunched app starts even on a bonded phone.
    /// Blocking on it would make pairing impossible exactly where it works.
    func testAnUnconfirmedBondIsSaidOutLoudRatherThanBlocking() async throws {
        let (rig, _) = try await rig(bonding: .unknown)

        let readiness = await rig.manager.pairingReadiness()

        XCTAssertTrue(readiness.blockers.isEmpty)
        XCTAssertTrue(readiness.canAttempt)
        XCTAssertTrue(readiness.bondIsUnconfirmed, "the screen says so; it does not pretend it knows")
    }

    // MARK: - Readiness reads, and sends nothing

    func testReadinessSendsNothing() async throws {
        let (rig, _) = try await rig()

        let readiness = await rig.manager.pairingReadiness()

        XCTAssertTrue(readiness.hasSelectedPump)
        XCTAssertTrue(readiness.hasPairingRecord)
        XCTAssertEqual(readiness.pumpSerial, Self.serial)
        XCTAssertEqual(readiness.serverKey, .present)
        XCTAssertTrue(readiness.canAttempt)
        XCTAssertEqual(rig.bleOperations.count, 0, "asking what pairing needs is free")
    }

    /// With no serial there is no `KeyRef` to ask about, and that is reported
    /// as unanswerable rather than as an absence.
    func testNoSerialMeansTheKeyQuestionCannotBeAsked() async throws {
        let (rig, environment) = try await rig(serial: nil)

        let readiness = await rig.manager.pairingReadiness()

        XCTAssertEqual(readiness.serverKey, .cannotTell)
        XCTAssertTrue(environment.serverKeySerials.isEmpty, "no serial, no question")
    }

    // MARK: - With nothing wired up at all

    func testAnUnlinkedBuildRefusesPairingWithTheFirstThingMissing() async {
        let pump: any YpsoPumpUIDriver = UnlinkedYpsoPump()

        let readiness = await pump.pairingReadiness()
        XCTAssertFalse(readiness.canAttempt)

        let result = await pump.pairPump()
        XCTAssertEqual(result, .notAttempted(.noPumpSelected))
    }
}

// MARK: - An engine that runs the command and never reports it

/// Drops the `finished` event, so the session sees a command that was sent
/// and never settled. That is the shape `Outcome.unknown` would otherwise be
/// the only source of, and for a pairing it has to read the same way.
private final class SilentFinishEngine: PumpEngine, @unchecked Sendable {
    let inner: ScriptedEngine

    init(inner: ScriptedEngine) { self.inner = inner }

    func pollEvent() -> Event? {
        while let event = inner.pollEvent() {
            if case .finished = event { continue }
            return event
        }
        return nil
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
    func pollTimeout() -> UInt64? { inner.pollTimeout() }
    func state() -> EngineState { inner.state() }
    func therapy() -> TherapyState { inner.therapy() }
    func `guard`(command: Command) throws -> Refusal? { try inner.guard(command: command) }
}

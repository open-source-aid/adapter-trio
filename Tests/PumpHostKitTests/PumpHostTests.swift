import XCTest
@testable import PumpHostKit
@testable import YpsoKit

/// A peripheral that answers everything, so the host loop is what is under
/// test rather than any device behaviour.
struct AlwaysAnswering: SimulatedPeripheral {
    var readPayload = Data([0x01, 0x02])
    var notifyAfterWrite: PumpNotification?

    func respond(to op: BleOp) -> BleResult {
        switch op {
        case .read: return .data(bytes: readPayload)
        default: return .done
        }
    }

    func notifications(after op: BleOp) -> [PumpNotification] {
        if case .write = op, let notification = notifyAfterWrite { return [notification] }
        return []
    }
}

// The driver's own table, from the registry. Nothing here is a copy of it:
// a characteristic is named the way `pump-ypso` names it and looked up.
let ypsoInfo: DriverInfo = {
    guard let info = YpsoDriver.info else {
        fatalError("this build of the bindings has no pump-ypso driver linked")
    }
    return info
}()

func ypsoCharacteristic(_ name: String) -> (service: Uuid, characteristic: Uuid) {
    guard let entry = ypsoInfo.gatt.first(where: { $0.name == name }) else {
        fatalError("pump-ypso does not declare a characteristic called \(name)")
    }
    return (entry.service, entry.characteristic)
}

let bolusEntry = ypsoCharacteristic("start stop bolus")
let statusEntry = ypsoCharacteristic("system status")
let bolusStatusEntry = ypsoCharacteristic("bolus status")
let controlService = bolusEntry.service
let bolusCharacteristic = bolusEntry.characteristic
let statusCharacteristic = statusEntry.characteristic

final class PumpHostTests: XCTestCase {
    private var info: DriverInfo { ypsoInfo }

    private func makeHost(
        engine: ScriptedEngine,
        device: any SimulatedPeripheral = AlwaysAnswering()
    ) -> (PumpHost, FaultInjectingTransport, InMemoryStore, VirtualClock) {
        let (services, transport, store, clock) = HostServices.inProcess(device: device)
        let host = PumpHost(
            driverInfo: info,
            engine: engine,
            services: services,
            resendable: YpsoDriver.resendableCharacteristics(in: info)
        )
        return (host, transport, store, clock)
    }

    // MARK: - The happy path

    func testRunsACommandToCompletionAndReportsIt() async throws {
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: Data([0x01]))) },
            { .ble(id: $0, op: .read(service: controlService, characteristic: statusCharacteristic)) }
        ], outcome: { _ in .completed(report: .delivered(milliunits: 2500)) }), for: .bolus)

        let (host, transport, _, _) = makeHost(engine: engine)
        let id = try await host.submit(.bolus(milliunits: 2500))

        let events = await host.events
        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty, "\(violations)")
        XCTAssertEqual(transport.log.count, 2)

        guard case let .finished(finishedID, outcome) = events.last else {
            return XCTFail("expected a finished event, got \(events)")
        }
        XCTAssertEqual(finishedID, id)
        XCTAssertEqual(outcome, .completed(report: .delivered(milliunits: 2500)))
    }

    func testStoreActionsReachTheStore() async throws {
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .store(id: $0, slot: .counters, class: .monotonic, bytes: Data([0x10, 0x20])) },
            { .load(id: $0, slot: .counters) }
        ]), for: .status)

        let (host, _, store, _) = makeHost(engine: engine)
        try await host.submit(.status)
        XCTAssertEqual(store.contents(of: .counters), Data([0x10, 0x20]))
    }

    /// Every action the contract has, dispatched to the right service. This is
    /// the coverage the hand-rolled codec's round-trip tests used to give:
    /// UniFFI owns the encoding now, so what is left to check is that the host
    /// routes each arm to the right place and answers with the right
    /// `Completion`.
    func testEveryActionKindIsDispatchedToItsService() async throws {
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .store(id: $0, slot: .session, class: .secret, bytes: Data([0xA1])) },
            { .load(id: $0, slot: .session) },
            { .erase(id: $0, slot: .session) },
            { .wrap(id: $0, plaintext: Data([0xDE, 0xAD])) },
            { .unwrap(id: $0, wrapped: Data([0x01, 0xDE, 0xAD])) },
            { .keyAgree(id: $0, key: "pairing", peerPublic: Data(repeating: 0x05, count: 32)) },
            { .random(id: $0, len: 8) },
            { .ble(id: $0, op: .requestFastInterval) }
        ]), for: .status)

        let (host, transport, store, _) = makeHost(engine: engine)
        try await host.submit(.status)

        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty, "\(violations)")
        // Erase ran last, so the slot is gone again.
        XCTAssertNil(store.contents(of: .session))
        XCTAssertEqual(transport.log, [.requestFastInterval])

        let transcript = await host.transcript
        // Every action is recorded twice — what was asked, then what came
        // back — plus the line that says the engine settled. A transcript
        // that only held the asking could not tell a pump that refused from
        // one that never answered.
        let asked = transcript.filter { $0.hasPrefix("op#") && !$0.contains(" -> ") }
        let answered = transcript.filter { $0.contains(" -> ") }
        XCTAssertEqual(asked.count, 8)
        XCTAssertEqual(answered.count, asked.count)
        XCTAssertTrue(transcript.contains { $0.hasPrefix("idle:") }, "\(transcript)")
        // E10: a transcript line never prints the secret it carried.
        XCTAssertTrue(transcript.contains { $0.contains("wrap Secret(2 bytes)") }, "\(transcript)")
        XCTAssertFalse(transcript.contains { $0.contains("dead") }, "\(transcript)")
    }

    // MARK: - Invariants

    func testRefusesACharacteristicTheDriverNeverAnnounced() async throws {
        let stranger = Data.uuid("00000000-0000-0000-0000-0000000000ff")!
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: stranger, data: Data([1]))) }
        ]), for: .status)

        let (host, transport, _, _) = makeHost(engine: engine)
        do {
            try await host.submit(.status)
            XCTFail("expected a violation")
        } catch let violation as Violation {
            XCTAssertEqual(violation, .unannouncedCharacteristic(service: controlService, characteristic: stranger))
        }
        XCTAssertTrue(transport.log.isEmpty, "the write must not reach the radio")
    }

    func testRefusesASubscriptionToACharacteristicNotDeclaredWithNotify() async throws {
        // Rule E9: announcing the characteristic is not enough, it has to be
        // announced *with notify*. pump-ypso now declares exactly one such
        // characteristic — it subscribes to the bolus-status notification —
        // so the refusal is tested against one of the many that carry no
        // notify, which is what an undeclared subscription looks like.
        XCTAssertTrue(
            info.gatt.contains { $0.notify == nil },
            "every characteristic now declares notify; this test has nothing left to refuse"
        )
        XCTAssertNil(
            info.gatt.first { $0.characteristic == statusCharacteristic }?.notify,
            "the characteristic this test subscribes to must be one without notify"
        )

        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .subscribe(service: controlService, characteristic: statusCharacteristic, kind: .notification)) }
        ]), for: .status)

        let (host, transport, _, _) = makeHost(engine: engine)
        do {
            try await host.submit(.status)
            XCTFail("expected a violation")
        } catch let violation as Violation {
            XCTAssertEqual(violation, .undeclaredSubscription(service: controlService, characteristic: statusCharacteristic))
        }
        XCTAssertTrue(transport.log.isEmpty)
    }

    func testAllowsASubscriptionTheDriverDeclaredWithNotify() async throws {
        let service = controlService
        let characteristic = Data.uuid("669a0c20-0008-969e-e211-fcbee58b7bc5")!
        var declared = info
        declared.gatt.append(GattChar(
            name: "control notify", service: service, characteristic: characteristic, notify: .notification
        ))

        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .subscribe(service: service, characteristic: characteristic, kind: .notification)) }
        ]), for: .status)

        let (services, transport, _, _) = HostServices.inProcess(device: AlwaysAnswering())
        let host = PumpHost(driverInfo: declared, engine: engine, services: services)
        try await host.submit(.status)

        XCTAssertEqual(transport.log.count, 1)
        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty, "\(violations)")
    }

    func testRefusesAStorageSlotTheDriverNeverAnnounced() async throws {
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .store(id: $0, slot: .driver(index: 7), class: .plain, bytes: Data([1])) }
        ]), for: .status)

        let (host, _, store, _) = makeHost(engine: engine)
        do {
            try await host.submit(.status)
            XCTFail("expected a violation")
        } catch let violation as Violation {
            XCTAssertEqual(violation, .unannouncedSlot(.driver(index: 7)))
        }
        XCTAssertNil(store.contents(of: .driver(index: 7)))
    }

    func testRefusesACommandTheDriverDoesNotSupport() async throws {
        // pump-ypso carries no `suspend`, so it must not even be offered to
        // the engine. The command set is the driver's, read from the registry:
        // a build without `--features delivery` drops `bolus` from it the same
        // way, and this check is what stops it being submitted.
        XCTAssertFalse(info.supports(.suspend))
        let (services, _, _, _) = HostServices.inProcess(device: AlwaysAnswering())
        let host = PumpHost(driverInfo: info, engine: ScriptedEngine(), services: services)

        do {
            try await host.submit(.suspend)
            XCTFail("expected a violation")
        } catch let violation as Violation {
            XCTAssertEqual(violation, .unsupportedCommand(.suspend))
        }
    }

    func testRefusesADeliveryCommandWhenTheDriverWasBuiltWithoutIt() async throws {
        // The same check, against the feature that actually drops commands.
        // With `delivery` off, `info.commands` has no bolus and this is the
        // path that refuses one; with it on, the bolus goes through.
        var readOnly = info
        readOnly.commands.removeAll { $0 == .bolus }
        readOnly.features = [Feature(name: "delivery", enabled: false)]

        let (services, transport, _, _) = HostServices.inProcess(device: AlwaysAnswering())
        let host = PumpHost(driverInfo: readOnly, engine: ScriptedEngine(), services: services)
        do {
            try await host.submit(.bolus(milliunits: 1000))
            XCTFail("expected a violation")
        } catch let violation as Violation {
            XCTAssertEqual(violation, .unsupportedCommand(.bolus))
        }
        XCTAssertTrue(transport.log.isEmpty, "nothing may reach the radio")

        // Cancelling must survive such a build: stopping is always allowed.
        XCTAssertTrue(readOnly.supports(.cancelTempBasal))
        XCTAssertTrue(readOnly.supports(.cancelExtendedBolus))
        XCTAssertTrue(readOnly.supports(.stop))
    }

    func testCatchesAWriteResentAfterATimeout() async throws {
        // The pump may have acted on the first copy; repeating it byte for
        // byte is how a driver double-delivers.
        let engine = ScriptedEngine()
        let payload = Data([0x01, 0x90])
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: payload)) }
        ]), for: .bolus)

        let (host, transport, _, _) = makeHost(engine: engine)
        transport.faultsByCharacteristic[bolusCharacteristic] = .timeout

        // First attempt times out.
        try await host.submit(.bolus(milliunits: 1500))

        // A driver that retries the identical write is caught here.
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: payload)) }
        ]), for: .status)
        do {
            try await host.submit(.status)
            XCTFail("expected a resend violation")
        } catch let violation as Violation {
            XCTAssertEqual(violation, .resentAfterTimeout(characteristic: bolusCharacteristic, bytes: payload.count))
        }
    }

    func testAllowsResendingAReadOnlyCharacteristicAfterATimeout() async throws {
        // A status poll changes nothing on the pump, so repeating it is safe
        // and the rule must not fire.
        let engine = ScriptedEngine()
        let payload = Data([0x00])
        let characteristic = bolusStatusEntry.characteristic
        XCTAssertTrue(YpsoDriver.resendableCharacteristics(in: info).contains(characteristic))
        let script = ScriptedEngine.Script(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: characteristic, data: payload)) }
        ])
        engine.setScript(script, for: .status)

        let (host, transport, _, _) = makeHost(engine: engine)
        transport.faultsByCharacteristic[characteristic] = .timeout
        try await host.submit(.status)
        try await host.submit(.status)

        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty, "\(violations)")
    }

    func testStopsAnEngineThatNeverSettles() async {
        let engine = LoopingEngine()
        let (services, _, _, _) = HostServices.inProcess(device: AlwaysAnswering())
        let host = PumpHost(driverInfo: info, engine: engine, services: services, stepBudget: 50)

        do {
            try await host.run()
            XCTFail("expected a budget violation")
        } catch let violation as Violation {
            XCTAssertEqual(violation, .neverSettled(afterSteps: 50))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: - Faults

    func testAnInterruptedBolusEndsUnknownRatherThanFailed() async throws {
        // The safety-critical case: the link dropped mid-bolus. The outcome
        // must be "we do not know", never "it failed", or Trio would be free
        // to retry it.
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: Data([0x01]))) },
            { .ble(id: $0, op: .read(service: controlService, characteristic: statusCharacteristic)) }
        ]), for: .bolus)

        let (host, transport, _, _) = makeHost(engine: engine)
        transport.faultsByStep[0] = .disconnected
        try await host.submit(.bolus(milliunits: 2000))

        let events = await host.events
        guard case let .finished(_, outcome) = events.last else {
            return XCTFail("expected a finished event, got \(events)")
        }
        XCTAssertEqual(outcome, .unknown)
        XCTAssertTrue(outcome.isDeliveryUncertain)
        XCTAssertTrue(engine.deliveryUncertain)
    }

    func testLinkLostMidBolusEndsUnknown() async throws {
        // The same rule on the other path into it: `handleLinkLost` rather
        // than a failed operation.
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: Data([0x01]))) }
        ], awaitsNotification: true), for: .bolus)

        let (host, _, _, _) = makeHost(engine: engine)
        try await host.submit(.bolus(milliunits: 2000))
        try await host.noteLinkLost()

        let events = await host.events
        XCTAssertTrue(events.contains { event in
            if case let .finished(_, outcome) = event { return outcome == .unknown }
            return false
        }, "an interrupted bolus must end unknown; got \(events)")
        XCTAssertTrue(engine.deliveryUncertain)
    }

    func testAnInterruptedStatusReadEndsFailedNotUnknown() async throws {
        // A read delivers nothing, so there is no ambiguity to preserve.
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .read(service: controlService, characteristic: statusCharacteristic)) }
        ]), for: .status)

        let (host, transport, _, _) = makeHost(engine: engine)
        transport.faultsByStep[0] = .disconnected
        try await host.submit(.status)

        let events = await host.events
        guard case let .finished(_, outcome) = events.last else {
            return XCTFail("expected a finished event, got \(events)")
        }
        XCTAssertEqual(outcome, .failed(failure: .disconnected))
        XCTAssertFalse(outcome.isDeliveryUncertain)
    }

    func testAStatusRefusalSurfacesTheDeviceCode() async throws {
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: Data([1]))) }
        ]), for: .bolus)

        let (host, transport, _, _) = makeHost(engine: engine)
        transport.faultsByStep[0] = .status(0x87)
        try await host.submit(.bolus(milliunits: 500))

        let events = await host.events
        guard case let .finished(_, outcome) = events.last else {
            return XCTFail("expected a finished event")
        }
        XCTAssertEqual(outcome, .failed(failure: .status(code: 0x87)))
    }

    func testAFailingStoreIsReportedToTheEngineRatherThanThrown() async throws {
        // A store that cannot write must not take the host down: the engine
        // decides what a lost counter means.
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .store(id: $0, slot: .counters, class: .monotonic, bytes: Data([1])) }
        ]), for: .status)

        let (services, _, store, _) = HostServices.inProcess(device: AlwaysAnswering())
        store.mode = .failing
        let host = PumpHost(driverInfo: info, engine: engine, services: services)
        try await host.submit(.status)

        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty, "\(violations)")
    }

    func testEmergencyStopPreemptsTheCommandInFlight() async throws {
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: Data([1]))) }
        ]), for: .bolus)

        let (host, _, _, _) = makeHost(engine: engine)
        _ = try engine.submit(command: .bolus(milliunits: 3000))
        try await host.emergencyStop()

        let therapy = await host.therapyState
        XCTAssertEqual(therapy.mode, .suspended)
    }

    func testLinkLossOutsideACommandIsForwarded() async throws {
        let engine = ScriptedEngine()
        let (host, _, _, _) = makeHost(engine: engine)
        try await host.noteLinkLost()
        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty)
    }

    // MARK: - Virtual time

    func testAdvancingTimeFiresTheEngineTimeout() async throws {
        // The pump acknowledges a bolus by notification, and never sends it.
        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: Data([1]))) }
        ], awaitsNotification: true), for: .bolus)

        let (host, _, _, _) = makeHost(engine: engine)
        // The command waits out the engine's own deadline rather than
        // returning while it is still pending. A host that stopped at the
        // first idle would report nothing for a command the engine had not
        // finished, which is indistinguishable from a pump that never
        // answered. Virtual time jumps, so this costs the test nothing.
        try await host.submit(.bolus(milliunits: 1000))

        let events = await host.events
        XCTAssertTrue(events.contains { event in
            if case let .finished(_, outcome) = event { return outcome == .unknown }
            return false
        }, "a bolus that timed out must end unknown; got \(events)")
    }

    func testWallClockReachesTheEngine() async throws {
        let engine = ScriptedEngine()
        let (host, _, _, _) = makeHost(engine: engine)
        try await host.noteWallClock()
        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty)
    }

    // MARK: - Notifications

    func testNotificationsReachTheEngine() async throws {
        let notification = PumpNotification(
            service: controlService,
            characteristic: statusCharacteristic,
            data: Data([0xAA])
        )
        var device = AlwaysAnswering()
        device.notifyAfterWrite = notification

        let engine = ScriptedEngine()
        engine.setScript(.init(actions: [
            { .ble(id: $0, op: .write(service: controlService, characteristic: bolusCharacteristic, data: Data([1]))) },
            { .ble(id: $0, op: .read(service: controlService, characteristic: statusCharacteristic)) }
        ]), for: .bolus)

        let (host, _, _, _) = makeHost(engine: engine, device: device)
        await host.start()
        try await host.submit(.bolus(milliunits: 100))
        // Give the forwarding task a turn, then drain.
        try await Task.sleep(nanoseconds: 50_000_000)
        try await host.run()
        await host.stopForwarding()

        let events = await host.events
        XCTAssertTrue(events.contains { event in
            if case let .log(_, line) = event { return line.hasPrefix("notify") }
            return false
        }, "expected the notification to reach the engine; got \(events)")
    }
}

/// An engine that always wants one more thing done.
private final class LoopingEngine: PumpEngine, @unchecked Sendable {
    private var next: UInt32 = 1

    func submit(command _: Command) throws -> UInt32 { 1 }
    func stop() -> UInt32 { 1 }
    func handleCompletion(id _: UInt32, completion _: Completion) throws {}
    func handleTimeout(nowMillis _: UInt64) {}
    func handleWallClock(unixMillis _: UInt64) {}
    func handleLinkLost() {}
    func handleNotification(notification _: PumpNotification) {}
    func pollEvent() -> Event? { nil }
    func pollTimeout() -> UInt64? { nil }
    func state() -> EngineState { .paired }
    func therapy() -> TherapyState { .runningState }
    func `guard`(command _: Command) throws -> Refusal? { nil }

    func pollAction() -> Action? {
        defer { next += 1 }
        return .ble(id: next, op: .requestFastInterval)
    }
}

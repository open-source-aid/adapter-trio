import XCTest
@testable import AdapterTrio
import YpsoKit

/// What the driver says about itself, read from the registry rather than from
/// a copy of it. These assertions are deliberately about *shape* — the table
/// exists, it is self-consistent, it matches the features this build declared
/// — because the contents are now the driver's to change.
final class YpsoDriverTests: XCTestCase {
    private var info: DriverInfo { ypsoInfo }

    func testTheDriverIsLinkedAndCompatible() throws {
        let handle = try YpsoDriver.require()
        XCTAssertEqual(handle.id(), "ypso")
        XCTAssertEqual(info.id, "ypso")
        XCTAssertEqual(info.name, "YpsoPump")
        XCTAssertEqual(info.kind, .pump)
        XCTAssertEqual(info.protocol, "ypso-ble")
        // `compatible` is the driver's own check, and the registry refuses an
        // engine when it is false.
        XCTAssertTrue(info.compatible)
        XCTAssertEqual(info.apiVersion, apiVersion())
    }

    func testTheGattTableIsTheDriversAndIsWellFormed() {
        // The host refuses any operation outside this table, so what matters
        // is that it is the driver's own and has no duplicates — not that it
        // has some number of rows a Swift file remembers. The previous
                // \(info.gatt.count), which is exactly the drift this removes.
        XCTAssertFalse(info.gatt.isEmpty)
        let pairs = info.gatt.map { "\($0.service.uuidString)/\($0.characteristic.uuidString)" }
        XCTAssertEqual(Set(pairs).count, pairs.count, "duplicate characteristic in the driver's table")
        XCTAssertEqual(Set(info.gatt.map(\.name)).count, info.gatt.count, "duplicate characteristic name")
        for entry in info.gatt {
            XCTAssertEqual(entry.service.count, 16)
            XCTAssertEqual(entry.characteristic.count, 16)
        }
    }

    func testServiceUUIDsShareTheDocumentedPrefix() {
        for service in Set(info.gatt.map(\.service)) {
            XCTAssertTrue(
                service.uuidString.hasPrefix("fb349b5f-8000-0080-0010-0000"),
                service.uuidString
            )
        }
    }

    func testTheDeclaredSlotsCarryTheRightProtection() {
        XCTAssertEqual(info.declaredClass(of: .session), .secret)
        XCTAssertEqual(info.declaredClass(of: .counters), .monotonic)
        XCTAssertEqual(info.declaredClass(of: .nonceState), .monotonic)
        // Anything else is unannounced, and the host refuses it.
        XCTAssertNil(info.declaredClass(of: .driver(index: 7)))
    }

    func testTheCommandSetFollowsTheFeaturesThisBuildDeclares() {
        // One build-time switch, two places it shows: `features` says whether
        // `delivery` was compiled in, and `commands` is what that produced.
        // They have to agree, or the host's refusal is checking the wrong set.
        let delivery = info.feature("delivery")
        for kind in [CommandKind.bolus, .rateBolus, .tempBasal, .extendedBolus, .setBasalProfile] {
            XCTAssertEqual(info.supports(kind), delivery, "\(kind) vs delivery=\(delivery)")
        }
        // Stop paths are never behind the feature: a build that can stop
        // delivery but not start it is a valid and safe configuration.
        XCTAssertTrue(info.supports(.cancelTempBasal))
        XCTAssertTrue(info.supports(.cancelExtendedBolus))
        XCTAssertTrue(info.supports(.stop))
        XCTAssertTrue(info.supports(.status))
    }

    func testVariantsFollowTheProtocolVariantFeature() {
        XCTAssertFalse(info.variants.isEmpty)
        XCTAssertEqual(info.variants.first?.id, "ypso")
        // `ypso-opn` is a build-time variant; it appears only when built.
        XCTAssertEqual(info.variants.contains { $0.id == "ypso-opn" }, info.feature("opn"))
    }

    func testTheRegistryMatchesItsOwnAdvertisementAndNothingElse() {
        func advertisement(named name: String?) -> Advertisement {
            Advertisement(
                address: Data([1, 2, 3, 4, 5, 6]), name: name, serviceUuids: [],
                manufacturerId: nil, manufacturerData: Data(), rssi: -60
            )
        }
        XCTAssertEqual(
            matchAdvertisement(advertisement: advertisement(named: "YpsoPump_3735928559")).first?.driverId,
            "ypso"
        )
        XCTAssertTrue(matchAdvertisement(advertisement: advertisement(named: "Dana-i")).isEmpty)
        XCTAssertTrue(matchAdvertisement(advertisement: advertisement(named: nil)).isEmpty)
        XCTAssertEqual(info.ble.namePrefixes, ["YpsoPump_"])
    }

    func testTheRegistryFindsTheDriverByIdAndNotByAnythingElse() {
        XCTAssertNotNil(driverById(id: "ypso"))
        XCTAssertNil(driverById(id: "omnipod"))
        XCTAssertEqual(drivers().map { $0.id() }, ["ypso"])
    }

    func testAnUnknownVariantIsRefusedRatherThanSubstituted() throws {
        let handle = try YpsoDriver.require()
        XCTAssertThrowsError(try handle.newEngine(
            variantId: "not-a-variant",
            config: Config(address: Data([1, 2, 3, 4, 5, 6]), utcOffsetSecs: 0)
        ))
    }

    // MARK: - Host policy

    func testEveryResendableCharacteristicIsOneTheDriverActuallyDeclares() {
        // The resendable set is host policy, so it is named rather than
        // spelled out as UUIDs — and a name the driver stopped declaring must
        // show up here rather than silently drop out of the set.
        let declared = Set(info.gatt.map(\.name))
        for name in YpsoDriver.selection.resendableCharacteristicNames {
            XCTAssertTrue(declared.contains(name), "pump-ypso no longer declares \(name)")
        }
        XCTAssertEqual(
            YpsoDriver.resendableCharacteristics(in: info).count,
            YpsoDriver.selection.resendableCharacteristicNames.count
        )
    }

    func testNoWritableControlCharacteristicIsResendable() {
        // The point of the set: the things that start or stop delivery are
        // never in it.
        let resendable = YpsoDriver.resendableCharacteristics(in: info)
        for name in ["start stop bolus", "start stop temp basal", "authorization password"] {
            guard let entry = info.gatt.first(where: { $0.name == name }) else { continue }
            XCTAssertFalse(resendable.contains(entry.characteristic), name)
        }
    }
}

/// The real engine, driven by the real host loop, across the real ABI.
///
/// This is what replaces the hand-rolled codec's round-trip tests: UniFFI owns
/// the encoding now, so what is worth proving from Swift is that an
/// `EngineHandle` *is* a `PumpEngine` and that actions and completions cross
/// the boundary intact.
///
/// It stops at `Unpaired`. Gap 2 of the bindings is real: bringing an engine
/// to `Paired` needs the driver's own stored session blob, whose encoding is
/// driver-private, and faking one here would put device knowledge in the host.
/// Everything past pairing is tested against `ScriptedEngine`.
final class EngineHandleTests: XCTestCase {
    private func makeEngine() throws -> EngineHandle {
        try YpsoDriver.require().newEngine(
            variantId: "ypso",
            config: Config(address: Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01]), utcOffsetSecs: 7200)
        )
    }

    func testTheGeneratedEngineIsAPumpEngine() throws {
        let engine: any PumpEngine = try makeEngine()
        XCTAssertEqual(engine.state(), .loading)
        XCTAssertEqual(engine.therapy(), .unknownState)
        XCTAssertNil(engine.pollTimeout())
    }

    func testTheHostLoopDrivesARealEngineToUnpaired() async throws {
        let engine = try makeEngine()
        let (services, transport, store, _) = HostServices.inProcess(device: AlwaysAnswering())
        let host = PumpHost(
            driverInfo: ypsoInfo,
            engine: engine,
            services: services,
            resendable: YpsoDriver.resendableCharacteristics(in: ypsoInfo)
        )

        try await host.run()

        let violations = await host.violations
        XCTAssertTrue(violations.isEmpty, "a real engine must not trip a host invariant: \(violations)")
        // Nothing stored: there was no session to find, so it never got as far
        // as the radio.
        XCTAssertNil(store.contents(of: .session))
        XCTAssertTrue(transport.log.isEmpty)
        // It asked for its session blob, and the host answered.
        let transcript = await host.transcript
        XCTAssertTrue(transcript.contains { $0.contains("load session") }, "\(transcript)")
        let state = await host.engineState
        XCTAssertEqual(state, .unpaired)
    }

    func testARealEngineRefusesADeliveryCommandItIsNotPairedFor() throws {
        // `guard` costs nothing and sends nothing. Refused means nothing
        // reached the pump, so the caller is free to change it and resubmit.
        let engine = try makeEngine()
        XCTAssertEqual(try engine.guard(command: .bolus(milliunits: 1000)), .notRunning)
    }

    func testACompletionForAnActionThatIsNotOutstandingIsRejected() throws {
        let engine = try makeEngine()
        XCTAssertThrowsError(try engine.handleCompletion(id: 9999, completion: .stored)) { error in
            guard case BindingError.NotPending = error else {
                return XCTFail("expected NotPending, got \(error)")
            }
        }
    }

    func testACompletionQuotingTheWrongIdIsRejected() throws {
        // E1: a completion answers exactly the action that asked for it. The
        // engine reports a wrong id as `NotPending` rather than `Mismatch` —
        // either way it is refused, and `PumpHost` turns the refusal into a
        // `.completionRejected` violation rather than carrying on.
        let engine = try makeEngine()
        _ = try engine.submit(command: .status)
        guard let action = engine.pollAction() else { return XCTFail("expected an action") }
        XCTAssertThrowsError(try engine.handleCompletion(id: action.id &+ 1, completion: .failed)) { error in
            switch error {
            case BindingError.NotPending, BindingError.Mismatch: break
            default: XCTFail("expected the completion to be refused, got \(error)")
            }
        }
        // The right id is still accepted afterwards.
        XCTAssertNoThrow(try engine.handleCompletion(id: action.id, completion: .loaded(bytes: nil)))
    }

    func testAStopIsAlwaysAcceptedAndCarriesACommandId() throws {
        let engine = try makeEngine()
        XCTAssertGreaterThan(engine.stop(), 0)
    }
}

/// Unit arithmetic that belongs to the adapter, and the rounding that belongs
/// to Rust. Both are exercised here; neither is reimplemented in Swift.
final class UnitsAndLimitsTests: XCTestCase {
    func testMilliUnitsConvertToDecimalExactly() {
        // Trio stores Decimal; going through Double would make 0.05 inexact.
        XCTAssertEqual(InsulinUnits.decimal(milliunits: 50), Decimal(string: "0.05"))
        XCTAssertEqual(InsulinUnits.decimal(milliunits: 2500), Decimal(string: "2.5"))
        XCTAssertEqual(InsulinUnits.decimalPerHour(milliunitsPerHour: 1250), Decimal(string: "1.25"))
        XCTAssertEqual(InsulinUnits.milliunits(Decimal(string: "2.37")!), 2370)
    }

    private let bolus = BoundsInsulin(min: 50, max: 30_000, tiers: [TierInsulin(from: 50, step: 50)])

    func testBoundsFloorNeverExceedsTheRequestedAmount() {
        // Guideline 13: Trio rounds with Bounds::floor before submitting, and
        // the rounding itself is in Rust so both platforms round identically.
        let requested = InsulinUnits.milliunits(Decimal(string: "2.37")!)
        let floored = boundsInsulinFloor(bounds: bolus, value: requested)
        XCTAssertEqual(floored, 2350)
        XCTAssertLessThanOrEqual(InsulinUnits.decimal(milliunits: floored!), Decimal(string: "2.37")!)
        // Above the maximum, floor clamps rather than refusing.
        XCTAssertEqual(boundsInsulinFloor(bounds: bolus, value: 99_999), 30_000)
        // Below the minimum there is no allowed value at all.
        XCTAssertNil(boundsInsulinFloor(bounds: bolus, value: 10))
    }

    func testTieredBoundsUseTheStepInForce() {
        // Some pumps use a finer increment for small boluses.
        let bounds = BoundsInsulin(min: 50, max: 30_000, tiers: [
            TierInsulin(from: 50, step: 50),
            TierInsulin(from: 2000, step: 100)
        ])
        XCTAssertEqual(boundsInsulinFloor(bounds: bounds, value: 1975), 1950)
        XCTAssertEqual(boundsInsulinFloor(bounds: bounds, value: 2150), 2100)
        XCTAssertTrue(boundsInsulinAllows(bounds: bounds, value: 2100))
        XCTAssertFalse(boundsInsulinAllows(bounds: bounds, value: 2150))
    }

    func testNearestIsAvailableForHostsThatWantIt() {
        // Loop and Trio floor; AAPS rounds to nearest. Both live in Rust so
        // there is only ever one implementation of either.
        XCTAssertEqual(boundsInsulinNearest(bounds: bolus, value: 2380), 2400)
        XCTAssertEqual(boundsInsulinFloor(bounds: bolus, value: 2380), 2350)
    }

    func testTempBasalIsCheckedAgainstRateAndDurationTogether() {
        let limits = Limits(
            bolus: bolus,
            basal: BoundsBasalRate(min: 0, max: 40_000, tiers: [TierBasalRate(from: 0, step: 10)]),
            tempBasalPercent: BoundsPercent(min: 0, max: 200, tiers: [TierPercent(from: 0, step: 10)]),
            tempBasalAbsolute: nil,
            tempBasalDuration: BoundsDuration(min: 900, max: 86_400, tiers: [TierDuration(from: 900, step: 900)]),
            extendedBolusDuration: nil
        )
        XCTAssertTrue(limitsAllowTempBasal(limits: limits, rate: .percent(percent: 150), seconds: 1800))
        XCTAssertFalse(limitsAllowTempBasal(limits: limits, rate: .percent(percent: 155), seconds: 1800))
        XCTAssertFalse(limitsAllowTempBasal(limits: limits, rate: .percent(percent: 150), seconds: 1000))
        // This pump declares no absolute temp basal, so an absolute one is out.
        XCTAssertFalse(limitsAllowTempBasal(limits: limits, rate: .absolute(milliunitsPerHour: 500), seconds: 1800))
    }

    func testHistoryEntryCarriesTheIdentityTrioSyncsOn() {
        XCTAssertEqual(historySyncId(serial: "3735928559", sequence: 42), "3735928559-42")
    }

    func testPercentTempBasalResolvesAgainstTheScheduledRate() {
        // Trio stores temp basals as absolute rates, so a percent has to be
        // resolved before it is written.
        XCTAssertEqual(TempBasalRate.percent(percent: 150).resolved(againstMilliunitsPerHour: 1000), 1500)
        XCTAssertEqual(TempBasalRate.percent(percent: 0).resolved(againstMilliunitsPerHour: 1000), 0)
        XCTAssertEqual(TempBasalRate.absolute(milliunitsPerHour: 1000).resolved(againstMilliunitsPerHour: 0), 1000)
    }

    func testNeutralTempBasalCountsAsAStopPath() {
        // Both of these are answered by Rust, so Swift and Kotlin cannot
        // disagree about what counts as a stop path.
        XCTAssertTrue(Command.tempBasal(rate: .percent(percent: 100), seconds: 1800).isStopPath)
        XCTAssertFalse(Command.tempBasal(rate: .percent(percent: 100), seconds: 1800).deliversInsulin)
        XCTAssertTrue(Command.tempBasal(rate: .percent(percent: 120), seconds: 1800).deliversInsulin)
        XCTAssertTrue(Command.bolus(milliunits: 1).deliversInsulin)
        XCTAssertTrue(Command.suspend.isStopPath)
        XCTAssertTrue(Command.cancelTempBasal.isStopPath)
        XCTAssertTrue(TempBasalRate.percent(percent: 100).isNeutral)
        XCTAssertFalse(TempBasalRate.absolute(milliunitsPerHour: 0).isNeutral)
    }

    func testCommandKindMatchesTheCommand() {
        XCTAssertEqual(Command.bolus(milliunits: 100).kind, .bolus)
        XCTAssertEqual(Command.cancelExtendedBolus.kind, .cancelExtendedBolus)
        XCTAssertEqual(Command.readHistory(after: 7, limit: nil).kind, .readHistory)
    }

    func testProfileLookupPicksTheSegmentInForce() {
        let profile = [
            BasalSegment(startSecs: 0, milliunitsPerHour: 800),
            BasalSegment(startSecs: 43200, milliunitsPerHour: 1250)
        ]
        XCTAssertEqual(profile.basalRate(atSecondsFromMidnight: 0), 800)
        XCTAssertEqual(profile.basalRate(atSecondsFromMidnight: 43199), 800)
        XCTAssertEqual(profile.basalRate(atSecondsFromMidnight: 43200), 1250)
        XCTAssertTrue(profile.isWellFormedBasalProfile)
    }

    func testAProfileMustStartAtMidnightAndBeOrdered() {
        XCTAssertFalse([BasalSegment(startSecs: 3600, milliunitsPerHour: 0)].isWellFormedBasalProfile)
        XCTAssertFalse([
            BasalSegment(startSecs: 0, milliunitsPerHour: 0),
            BasalSegment(startSecs: 0, milliunitsPerHour: 0)
        ].isWellFormedBasalProfile)
        XCTAssertFalse([BasalSegment]().isWellFormedBasalProfile)
    }

    func testPumpClockDriftIsSymmetric() {
        XCTAssertEqual(
            PumpClock.drift(localSeconds: 100, utcOffsetSecs: 0, nowUnixMillis: 90_000), 10
        )
        XCTAssertEqual(
            PumpClock.drift(localSeconds: 100, utcOffsetSecs: 0, nowUnixMillis: 110_000), 10
        )
        // The pump's clock is local, so the configured offset shifts it.
        XCTAssertEqual(
            PumpClock.utcMillis(localSeconds: 7200, utcOffsetSecs: 7200), 0
        )
    }

    func testOutcomesSayWhetherDeliveryIsUncertain() {
        XCTAssertTrue(Outcome.unknown.isDeliveryUncertain)
        XCTAssertFalse(Outcome.failed(failure: .disconnected).isDeliveryUncertain)
        XCTAssertFalse(Outcome.refused(refusal: .outOfLimits).isDeliveryUncertain)
        XCTAssertFalse(Outcome.completed(report: .done).isDeliveryUncertain)
    }

    func testUuidTextRoundTrips() {
        let text = "fb349b5f-8000-0080-0010-0000adde0000"
        let bytes = Data.uuid(text)
        XCTAssertEqual(bytes?.count, 16)
        XCTAssertEqual(bytes?.uuidString, text)
        XCTAssertNil(Data.uuid("not a uuid"))
    }
}

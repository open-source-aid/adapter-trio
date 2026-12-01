import Foundation
@testable import LoopKit
import PumpHostKit
@testable import TrioPumpAdapter
import XCTest

/// History identity, and the doses Trio stores from it.
final class HistoryMappingTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func entry(_ event: HistoryEvent, sequence: UInt32 = 7) -> HistoryEntry {
        HistoryEntry(
            sequence: sequence,
            unixMillis: 1_700_000_000_000,
            pumpLocalSeconds: nil,
            event: event,
            raw: Data([0xDE, 0xAD])
        )
    }

    /// An extended bolus is either this adapter's temp basal being delivered
    /// or a dose the user placed on the pump, and the two are the same record
    /// shape. The driver says which; nothing here guesses.
    func testAnExtendedBolusTheUserPlacedOnThePumpIsReportedAsInsulin() {
        let event = entry(.bolus(
            kind: .extended,
            requestedMilliunits: 1500,
            deliveredMilliunits: 1500,
            seconds: 3600,
            automatic: false,
            inProgress: false,
            emulated: false
        ))
        let pumpEvent = HistoryMapping.newPumpEvent(
            from: event, serial: "TEST0001", profile: [], timeZone: utc, insulinType: nil
        )
        XCTAssertEqual(pumpEvent?.type, .bolus)
        XCTAssertEqual(pumpEvent?.dose?.deliveredUnits, 1.5, "the insulin went in and has to count")
        XCTAssertNil(
            TrioPumpManager.emulationInternal(pumpEvent!),
            "and it is not kept out of Trio's record"
        )
    }

    /// The same record, flagged by the driver as its own emulation. The rate
    /// is already reported from what was commanded, so reporting this too
    /// would count the same insulin twice.
    func testTheEmulationsOwnExtendedBolusCarriesNoDose() {
        let event = entry(.bolus(
            kind: .extended,
            requestedMilliunits: 1000,
            deliveredMilliunits: 1000,
            seconds: 1800,
            automatic: true,
            inProgress: false,
            emulated: true
        ))
        let pumpEvent = HistoryMapping.newPumpEvent(
            from: event, serial: "TEST0001", profile: [], timeZone: utc, insulinType: nil
        )
        XCTAssertNil(pumpEvent?.dose)
        XCTAssertNotNil(
            TrioPumpManager.emulationInternal(pumpEvent!),
            "it belongs in the pump log, not in Trio's history"
        )
    }

    func testSyncIdentifierComesFromTheAbiNotFromThisPackage() {
        XCTAssertEqual(
            HistoryMapping.syncIdentifier(serial: "TEST0001", sequence: 7),
            historySyncId(serial: "TEST0001", sequence: 7)
        )
        // The identity is the serial *and* the sequence: two pumps can both
        // have record 7.
        XCTAssertNotEqual(
            HistoryMapping.syncIdentifier(serial: "TEST0001", sequence: 7),
            HistoryMapping.syncIdentifier(serial: "TEST0002", sequence: 7)
        )
    }

    func testBolusCarriesTheSyncIdentityAndTheExactAmounts() {
        let event = entry(.bolus(
            kind: .normal,
            requestedMilliunits: 2350,
            deliveredMilliunits: 2350,
            seconds: 70,
            automatic: false,
            inProgress: false,
                emulated: false
        ))
        let pumpEvent = HistoryMapping.newPumpEvent(
            from: event, serial: "TEST0001", profile: [], timeZone: utc, insulinType: nil
        )

        XCTAssertEqual(pumpEvent?.raw, HistoryMapping.rawIdentity(serial: "TEST0001", sequence: 7))
        XCTAssertEqual(pumpEvent?.type, .bolus)
        XCTAssertEqual(pumpEvent?.dose?.value, 2.35)
        XCTAssertEqual(pumpEvent?.dose?.deliveredUnits, 2.35)
        XCTAssertFalse(pumpEvent?.dose?.isMutable ?? true)
        // LoopKit rewrites `syncIdentifier` as the hex of `raw`, so the
        // identity has to travel in `raw` — and it does, one to one.
        XCTAssertEqual(pumpEvent?.dose?.syncIdentifier, pumpEvent?.raw.hexadecimalString)
    }

    func testBolusInProgressIsMutable() {
        let event = entry(.bolus(
            kind: .smb,
            requestedMilliunits: 1000,
            deliveredMilliunits: 400,
            seconds: 30,
            automatic: true,
            inProgress: true,
                emulated: false
        ))
        let pumpEvent = HistoryMapping.newPumpEvent(
            from: event, serial: "TEST0001", profile: [], timeZone: utc, insulinType: nil
        )
        XCTAssertTrue(pumpEvent?.dose?.isMutable ?? false)
        XCTAssertEqual(pumpEvent?.dose?.automatic, true)
    }

    func testPercentTempBasalInHistoryIsStoredAsAnAbsoluteRate() {
        let profile = [BasalSegment(startSecs: 0, milliunitsPerHour: 1000)]
        let event = entry(.tempBasal(rate: .percent(percent: 150), seconds: 1800, phase: .ended))
        let pumpEvent = HistoryMapping.newPumpEvent(
            from: event, serial: "TEST0001", profile: profile, timeZone: utc, insulinType: nil
        )
        XCTAssertEqual(pumpEvent?.dose?.unit, .unitsPerHour)
        XCTAssertEqual(pumpEvent?.dose?.value, 1.5)
        XCTAssertFalse(pumpEvent?.dose?.isMutable ?? true)
    }

    func testPercentTempBasalWithNoProfileIsRecordedWithoutInventingARate() {
        let event = entry(.tempBasal(rate: .percent(percent: 150), seconds: 1800, phase: .running))
        let pumpEvent = HistoryMapping.newPumpEvent(
            from: event, serial: "TEST0001", profile: [], timeZone: utc, insulinType: nil
        )
        XCTAssertNotNil(pumpEvent, "the record still has an identity and must not be dropped")
        XCTAssertNil(pumpEvent?.dose, "no dose rather than a guessed one")
    }

    func testAlarmsMapToLoopKitAlarmTypes() {
        XCTAssertEqual(HistoryMapping.alarmType(Alarm(kind: .reservoirEmpty, code: 1)), .noInsulin)
        XCTAssertEqual(HistoryMapping.alarmType(Alarm(kind: .batteryEmpty, code: 2)), .noPower)
        XCTAssertEqual(HistoryMapping.alarmType(Alarm(kind: .batteryLow, code: 3)), .lowPower)
        XCTAssertEqual(HistoryMapping.alarmType(Alarm(kind: .reservoirLow, code: 4)), .lowInsulin)
        XCTAssertEqual(HistoryMapping.alarmType(Alarm(kind: .occlusion, code: 5)), .occlusion)
        XCTAssertEqual(HistoryMapping.alarmType(Alarm(kind: .other, code: 42)), .other("42"))
    }

    func testUnrecognisedRecordsKeepTheirIdentity() {
        let pumpEvent = HistoryMapping.newPumpEvent(
            from: entry(.unrecognized(detail: "0x9f"), sequence: 11),
            serial: "TEST0001",
            profile: [],
            timeZone: utc,
            insulinType: nil
        )
        XCTAssertEqual(pumpEvent?.raw, HistoryMapping.rawIdentity(serial: "TEST0001", sequence: 11))
        XCTAssertNil(pumpEvent?.dose)
    }
}

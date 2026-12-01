import Foundation
import PumpHostKit
@testable import TrioPumpAdapter
import XCTest

/// The arithmetic rules from the mapping tables, checked for exactness rather
/// than for "close enough" — the whole reason Trio stores `Decimal`.
final class UnitConversionTests: XCTestCase {
    func testDoubleFromLoopKitBecomesTheDecimalTheUserTyped() {
        // `Decimal(2.37)` would be the binary double's value. The user asked
        // for 2.37 units and that is what has to be converted.
        XCTAssertEqual(TrioInsulin.decimalUnits(fromLoopKit: 2.37), Decimal(string: "2.37"))
        XCTAssertEqual(TrioInsulin.decimalUnits(fromLoopKit: 0.05), Decimal(string: "0.05"))
        XCTAssertEqual(TrioInsulin.decimalUnits(fromLoopKit: 0.1), Decimal(string: "0.1"))
    }

    func testMilliunitsAreExactAndNeverRoundUp() {
        XCTAssertEqual(TrioInsulin.milliunits(flooring: Decimal(string: "2.37")!), 2370)
        XCTAssertEqual(TrioInsulin.milliunits(flooring: Decimal(string: "0.05")!), 50)
        // 2.3749 U must not become 2375 mU.
        XCTAssertEqual(TrioInsulin.milliunits(flooring: Decimal(string: "2.3749")!), 2374)
        XCTAssertEqual(TrioInsulin.milliunits(flooring: Decimal(string: "0.0009")!), 0)
    }

    func testDecimalRoundTripIsExact() {
        for milliunits: UInt32 in [50, 2350, 2370, 10000, 30000] {
            XCTAssertEqual(
                TrioInsulin.decimalUnits(milliunits: milliunits),
                Decimal(milliunits) / 1000,
                "exact decimal for \(milliunits) mU"
            )
        }
    }

    func testBolusFloorsToTheDeviceGridAndNeverExceedsTheRequest() {
        let requested = TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: 2.37))
        XCTAssertEqual(requested, 2370)

        let floored = DeviceGrid.bolus(flooring: requested, in: TestDriver.limits.bolus)
        // The pump's step is 0.05 U, so 2.37 U can only be 2.35 U.
        XCTAssertEqual(floored, 2350)
        XCTAssertLessThanOrEqual(floored!, requested, "the pump is never handed more than was asked for")
        XCTAssertEqual(TrioInsulin.decimalUnits(milliunits: floored!), Decimal(string: "2.35"))
    }

    func testAmountBelowTheSmallestSupportedBolusIsRefusedNotRoundedUp() {
        // 0.01 U with a 0.05 U minimum: there is nothing at or below it.
        let requested = TrioInsulin.milliunits(flooring: TrioInsulin.decimalUnits(fromLoopKit: 0.01))
        XCTAssertNil(DeviceGrid.bolus(flooring: requested, in: TestDriver.limits.bolus))
    }

    func testDurationsAreWholeMinutes() {
        // 29 minutes 59 seconds, on a pump whose step is 15 minutes.
        XCTAssertEqual(
            DeviceGrid.duration(flooringSeconds: 1799, in: TestDriver.limits.tempBasalDuration),
            900
        )
        XCTAssertEqual(
            DeviceGrid.duration(flooringSeconds: 1800, in: TestDriver.limits.tempBasalDuration),
            1800
        )
    }

    func testPercentTempBasalResolvesAgainstTheActiveProfile() {
        // 1.00 U/h until 08:00, 2.00 U/h after.
        let profile = [
            BasalSegment(startSecs: 0, milliunitsPerHour: 1000),
            BasalSegment(startSecs: 8 * 3600, milliunitsPerHour: 2000)
        ]
        let utc = TimeZone(secondsFromGMT: 0)!
        let sixAm = Date(timeIntervalSince1970: 6 * 3600)
        let tenAm = Date(timeIntervalSince1970: 10 * 3600)

        XCTAssertEqual(
            TempBasalResolution.absoluteMilliunitsPerHour(
                .percent(percent: 150), profile: profile, at: sixAm, timeZone: utc
            ),
            1500
        )
        // The same percentage is a different rate in the next segment. This is
        // why Trio stores absolute rates and resolves at the time it happened.
        XCTAssertEqual(
            TempBasalResolution.absoluteMilliunitsPerHour(
                .percent(percent: 150), profile: profile, at: tenAm, timeZone: utc
            ),
            3000
        )
        XCTAssertEqual(
            TempBasalResolution.absoluteMilliunitsPerHour(
                .absolute(milliunitsPerHour: 750), profile: profile, at: tenAm, timeZone: utc
            ),
            750
        )
    }

    func testPercentCannotBeResolvedWithoutAProfile() {
        // No guess, no default, no zero: nil, so the caller says so.
        XCTAssertNil(TempBasalResolution.absoluteMilliunitsPerHour(
            .percent(percent: 150), profile: [], at: Date(), timeZone: TimeZone(secondsFromGMT: 0)!
        ))
    }

    func testAbsoluteRequestBecomesAFlooredPercentOnAPercentOnlyPump() {
        let profile = [BasalSegment(startSecs: 0, milliunitsPerHour: 1000)]
        let utc = TimeZone(secondsFromGMT: 0)!
        // 1.37 U/h against a 1.00 U/h profile is 137 %, and the pump's step is
        // 10 %, so 130 % — under the request, never over it.
        let percent = TempBasalResolution.percent(
            forAbsoluteMilliunitsPerHour: 1370,
            profile: profile,
            at: Date(timeIntervalSince1970: 3600),
            timeZone: utc,
            bounds: TestDriver.percentOnlyLimits.tempBasalPercent!
        )
        XCTAssertEqual(percent, 130)
        XCTAssertEqual(
            TempBasalRate.percent(percent: percent!).resolved(againstMilliunitsPerHour: 1000),
            1300
        )
    }

    /// The grid Loop is offered has to be the device's own, with the rates it
    /// cannot deliver removed and nothing else.
    ///
    /// Asking the question in `Double` quietly drops rates: 0.23 U/h has no
    /// exact `Double`, and converting it back lands on 229 mU/h, which is off
    /// the device's 10 mU grid — so the device appears to refuse a rate it
    /// accepts. The hole is invisible unless the grid is read whole.
    @MainActor
    func testTheGridOfferedToLoopHasNoHolesAboveItsFloor() async {
        // A pump whose temp basal is emulated with an extended bolus: 0.01
        // U/h steps, and a bolus that cannot go below 0.10 U.
        let limits = Limits(
            bolus: BoundsInsulin(min: 100, max: 25000, tiers: [TierInsulin(from: 0, step: 100)]),
            basal: BoundsBasalRate(min: 0, max: 40000, tiers: [TierBasalRate(from: 0, step: 10)]),
            tempBasalPercent: nil,
            tempBasalAbsolute: BoundsBasalRate(min: 0, max: 40000, tiers: [TierBasalRate(from: 0, step: 10)]),
            tempBasalDuration: BoundsDuration(min: 900, max: 14400, tiers: [TierDuration(from: 0, step: 900)]),
            extendedBolusDuration: BoundsDuration(min: 900, max: 43200, tiers: [TierDuration(from: 0, step: 60)])
        )
        let rig = TestRig()
        await rig.settle()
        rig.reportDeviceInfo(limits: limits)

        let rates = rig.manager.supportedBasalRates
        XCTAssertEqual(rates.first, 0, "a suspend is always deliverable")

        // 0.10 U over Loop's half hour is 0.20 U/h: the floor, and every
        // 0.01 step above it.
        let above = rates.filter { $0 >= 0.2 && $0 <= 1.0 }
        XCTAssertEqual(above.count, 81, "0.20 to 1.00 in 0.01 steps, both ends included")
        XCTAssertTrue(
            above.contains { abs($0 - 0.23) < 0.0005 },
            "0.23 U/h is 0.115 U over the window, well above the minimum bolus"
        )
        for (lower, upper) in zip(above, above.dropFirst()) {
            XCTAssertEqual(upper - lower, 0.01, accuracy: 0.0005, "no hole between \(lower) and \(upper)")
        }

        // And the bottom really is cut: 0.19 U/h is 0.095 U, under the
        // smallest bolus the pump can meter out.
        XCTAssertFalse(rates.contains { $0 > 0 && $0 < 0.2 }, "nothing undeliverable is offered")
    }

    /// Loop reads the grid whenever it likes, including in the seconds after
    /// a launch when no device has answered yet. The family's own numbers
    /// stand in — and they have to be cut at the same floor, or a rate taken
    /// from them is refused the moment it is commanded and the cycle fails.
    @MainActor
    func testTheGridOfferedBeforeThePumpAnswersIsAlsoCutAtTheFloor() async {
        let rig = TestRig()
        await rig.settle()
        // No `reportDeviceInfo`: this is a manager that has not reached a pump.
        let rates = rig.manager.supportedBasalRates

        XCTAssertFalse(rates.isEmpty, "a grid is offered even with no device")
        XCTAssertFalse(
            rates.contains { $0 > 0 && $0 < 0.2 },
            "the family's smallest bolus is 0.10 U, so nothing under 0.20 U/h is deliverable over 30 min"
        )
        XCTAssertEqual(rig.manager.roundToSupportedBasalRate(unitsPerHour: 0.15), 0, "and rounding agrees")
    }
}

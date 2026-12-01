import Foundation
import PumpHostKit

// The unit arithmetic the mapping tables put on the *adapter*.
//
// Two conversions meet here and they are not the same conversion:
//
// * **Trio's side is `Decimal`.** Guideline 13 is explicit: `Decimal(mU) / 1000`,
//   and never through `Double`. `PumpHostKit.InsulinUnits` already does that
//   exactly, and nothing here re-implements it.
// * **LoopKit's side is `Double`.** `enactBolus(units:)`, `supportedBolusVolumes`
//   and `DoseEntry.value` are all `Double`, so a `Double` has to appear
//   somewhere. The rule this file enforces is *where*: a `Double` is converted
//   to `Decimal` on the way in, before any arithmetic, and a `Decimal` is
//   converted to `Double` on the way out, after all of it. No intermediate
//   value is ever a `Double`.
//
// Rounding to the device grid is not here either: `boundsInsulinFloor` and
// friends are in Rust, so Swift and Kotlin cannot round differently.

public enum TrioInsulin {
    // MARK: - In, from LoopKit

    /// A `Double` from LoopKit as the `Decimal` the user actually asked for.
    ///
    /// Not `Decimal(units)`: that initialiser takes the binary value, and the
    /// binary value of `2.37` is `2.36999999999999988...`. Swift's
    /// `description` is the shortest decimal that round-trips to the same
    /// `Double`, which for every number a bolus field can produce is the
    /// number the user typed. Parsing that is the only conversion that gives
    /// 2.37 back.
    public static func decimalUnits(fromLoopKit units: Double) -> Decimal {
        guard units.isFinite else { return 0 }
        return Decimal(string: "\(units)", locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(units)
    }

    /// Whole milliunits at or below `units`.
    ///
    /// Rounds *down*, always: the pump must never be handed more than was
    /// asked for. This is the first of the two floors — the second is the
    /// device grid, below.
    public static func milliunits(flooring units: Decimal) -> UInt32 {
        guard units > 0 else { return 0 }
        var scaled = units * 1000
        var floored = Decimal()
        NSDecimalRound(&floored, &scaled, 0, .down)
        let number = NSDecimalNumber(decimal: floored)
        guard number.doubleValue < Double(UInt32.max) else { return UInt32.max }
        return number.uint32Value
    }

    // MARK: - Out, to LoopKit

    /// The exact `Decimal` for a milliunit amount. This is what Trio stores.
    public static func decimalUnits(milliunits: UInt32) -> Decimal {
        InsulinUnits.decimal(milliunits: milliunits)
    }

    /// The same amount as the `Double` LoopKit's API asks for.
    ///
    /// One conversion, at the boundary, from the exact decimal — never from a
    /// running `Double` total.
    public static func loopKitUnits(milliunits: UInt32) -> Double {
        NSDecimalNumber(decimal: InsulinUnits.decimal(milliunits: milliunits)).doubleValue
    }

    public static func loopKitUnitsPerHour(milliunitsPerHour: UInt32) -> Double {
        NSDecimalNumber(decimal: InsulinUnits.decimalPerHour(milliunitsPerHour: milliunitsPerHour)).doubleValue
    }
}

// MARK: - The device grid

/// Snapping a requested amount to a value the device actually accepts.
///
/// Trio and Loop both round with `Bounds::floor`; `Bounds::nearest` is AAPS,
/// and `nearest` can round *up*, which is the whole reason the two apps differ
/// here. Every function below calls the Rust floor and none of them reproduce
/// it.
public enum DeviceGrid {
    /// The greatest supported bolus at or below `requested`, or nil when the
    /// device supports nothing that small.
    public static func bolus(flooring requested: UInt32, in bounds: BoundsInsulin) -> UInt32? {
        guard let value = boundsInsulinFloor(bounds: bounds, value: requested) else { return nil }
        // The Rust floor is the authority; this is a seat belt on the one
        // property the whole file exists to protect.
        return value <= requested ? value : nil
    }

    public static func basalRate(flooring requested: UInt32, in bounds: BoundsBasalRate) -> UInt32? {
        guard let value = boundsBasalRateFloor(bounds: bounds, value: requested) else { return nil }
        return value <= requested ? value : nil
    }

    public static func percent(flooring requested: UInt16, in bounds: BoundsPercent) -> UInt16? {
        guard let value = boundsPercentFloor(bounds: bounds, value: requested) else { return nil }
        return value <= requested ? value : nil
    }

    /// Durations are whole minutes in Trio, so the seconds are floored to a
    /// minute boundary *before* the device grid is applied.
    public static func duration(flooringSeconds requested: UInt64, in bounds: BoundsDuration) -> UInt64? {
        let wholeMinutes = (requested / 60) * 60
        guard let value = boundsDurationFloor(bounds: bounds, value: wholeMinutes) else { return nil }
        return value <= requested ? value : nil
    }

    /// `supportedBolusVolumes`, as LoopKit wants it: every value the device
    /// accepts, in units.
    public static func bolusVolumes(_ bounds: BoundsInsulin) -> [Double] {
        boundsInsulinValues(bounds: bounds).map(TrioInsulin.loopKitUnits(milliunits:))
    }

    /// The same grids from the driver's `Nominal`, which is what a family
    /// says about itself before any device has been reached. The two bound
    /// types carry the same fields; only their names differ.
    public static func bolusVolumes(_ bounds: NominalBoundsInsulin) -> [Double] {
        bolusVolumes(BoundsInsulin(min: bounds.min, max: bounds.max, tiers: bounds.tiers))
    }

    public static func basalRates(_ bounds: NominalBoundsBasalRate) -> [Double] {
        basalRates(BoundsBasalRate(min: bounds.min, max: bounds.max, tiers: bounds.tiers))
    }

    public static func basalRates(_ bounds: BoundsBasalRate) -> [Double] {
        boundsBasalRateValues(bounds: bounds).map(TrioInsulin.loopKitUnitsPerHour(milliunitsPerHour:))
    }
}

// MARK: - Temp basal, percent to absolute

public enum TempBasalResolution {
    /// Trio stores every temp basal as an absolute rate, so a `.percent` rate
    /// the device reports has to be resolved against the profile that was
    /// active when it started.
    ///
    /// Returns nil when there is no profile to resolve against — which is a
    /// real state, not an error to paper over with a guess. A caller that
    /// cannot resolve a percent must say so rather than invent a rate.
    public static func absoluteMilliunitsPerHour(
        _ rate: TempBasalRate,
        profile: [BasalSegment],
        at date: Date,
        timeZone: TimeZone
    ) -> UInt32? {
        switch rate {
        case let .absolute(milliunitsPerHour):
            return milliunitsPerHour
        case .percent:
            guard let scheduled = scheduledMilliunitsPerHour(profile: profile, at: date, timeZone: timeZone) else {
                return nil
            }
            return rate.resolved(againstMilliunitsPerHour: scheduled)
        }
    }

    /// The profile's rate at a wall-clock instant, in the pump's time zone.
    public static func scheduledMilliunitsPerHour(
        profile: [BasalSegment],
        at date: Date,
        timeZone: TimeZone
    ) -> UInt32? {
        guard !profile.isEmpty else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.hour, .minute, .second], from: date)
        let offset = UInt64((components.hour ?? 0) * 3600 + (components.minute ?? 0) * 60 + (components.second ?? 0))
        return profile.basalRate(atSecondsFromMidnight: offset)
    }

    /// The other direction: Trio asks for an absolute rate, and a device that
    /// only takes percentages needs one. Floors the percent, so the pump is
    /// never asked for more than the absolute rate requested.
    public static func percent(
        forAbsoluteMilliunitsPerHour requested: UInt32,
        profile: [BasalSegment],
        at date: Date,
        timeZone: TimeZone,
        bounds: BoundsPercent
    ) -> UInt16? {
        guard let scheduled = scheduledMilliunitsPerHour(profile: profile, at: date, timeZone: timeZone),
              scheduled > 0
        else { return nil }
        let exact = (UInt64(requested) * 100) / UInt64(scheduled)
        let capped = UInt16(min(exact, UInt64(UInt16.max)))
        return DeviceGrid.percent(flooring: capped, in: bounds)
    }
}

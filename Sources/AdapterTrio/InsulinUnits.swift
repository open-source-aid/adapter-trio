import Foundation

// The unit arithmetic the mapping tables put on the *adapter*.

public enum TrioInsulin {
    // MARK: - In, from LoopKit

    /// A `Double` from LoopKit as the `Decimal` the user actually asked for.
    public static func decimalUnits(fromLoopKit units: Double) -> Decimal {
        guard units.isFinite else { return 0 }
        return Decimal(string: "\(units)", locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(units)
    }

    /// Whole milliunits at or below `units`.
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

    /// The exact `Decimal` for a milliunit amount.
    public static func decimalUnits(milliunits: UInt32) -> Decimal {
        InsulinUnits.decimal(milliunits: milliunits)
    }

    /// The same amount as the `Double` LoopKit's API asks for.
    public static func loopKitUnits(milliunits: UInt32) -> Double {
        NSDecimalNumber(decimal: InsulinUnits.decimal(milliunits: milliunits)).doubleValue
    }

    public static func loopKitUnitsPerHour(milliunitsPerHour: UInt32) -> Double {
        NSDecimalNumber(decimal: InsulinUnits.decimalPerHour(milliunitsPerHour: milliunitsPerHour)).doubleValue
    }
}

// MARK: - The device grid

/// Snapping a requested amount to a value the device actually accepts.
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
    /// says about itself before any device has been reached.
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
    /// only takes percentages needs one.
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

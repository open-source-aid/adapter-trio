import Foundation

// Unit arithmetic that belongs to the *adapter*, not to the driver and not to
// the bindings.
//
// The ABI carries integers: milliunits, milliunits per hour, whole percent,
// whole seconds. Rounding to the device grid is in Rust — `boundsInsulinFloor`
// and friends — so there is no second implementation of it here. What is here
// is the three things guideline 13 puts on the Trio side and the bindings do
// not export: exact `Decimal` conversion, resolving a percent temp basal
// against the active profile, and comparing the pump's clock to ours.

// MARK: - Decimal, exactly

public enum InsulinUnits {
    /// Exact conversion for Trio's `Decimal` storage. Never via `Double`:
    /// 0.05 U has to stay 0.05 U.
    public static func decimal(milliunits: UInt32) -> Decimal { Decimal(milliunits) / 1000 }

    /// Exact conversion from Trio's `Decimal`. Rounding to the pump's grid is
    /// a separate step — `boundsInsulinFloor`, which is the rule guideline 13
    /// names for Trio — and this does not do it.
    public static func milliunits(_ units: Decimal) -> UInt32 {
        NSDecimalNumber(decimal: units * 1000).uint32Value
    }

    public static func decimalPerHour(milliunitsPerHour: UInt32) -> Decimal {
        Decimal(milliunitsPerHour) / 1000
    }
}

// MARK: - Temp basal

public extension TempBasalRate {
    /// 100 % is neutral: it changes nothing, which is why the driver counts it
    /// as a stop path.
    var isNeutral: Bool {
        if case let .percent(percent) = self { return percent == 100 }
        return false
    }

    /// Trio stores every temp basal as an absolute rate, so a `.percent` rate
    /// has to be resolved against the active profile before it is written to
    /// Core Data.
    func resolved(againstMilliunitsPerHour scheduled: UInt32) -> UInt32 {
        switch self {
        case let .absolute(rate):
            return rate
        case let .percent(percent):
            let scaled = UInt64(scheduled) * UInt64(percent) / 100
            return UInt32(min(scaled, UInt64(UInt32.max)))
        }
    }
}

// MARK: - Basal profiles

public extension Array where Element == BasalSegment {
    /// A 24-hour profile has to start at midnight and run forwards. The engine
    /// refuses a malformed one, but an adapter is better off not building one.
    var isWellFormedBasalProfile: Bool {
        guard let first else { return false }
        guard first.startSecs == 0 else { return false }
        return zip(self, dropFirst()).allSatisfy { $0.startSecs < $1.startSecs }
    }

    /// The scheduled rate at an offset from midnight.
    func basalRate(atSecondsFromMidnight offset: UInt64) -> UInt32? {
        last { $0.startSecs <= offset }?.milliunitsPerHour ?? first?.milliunitsPerHour
    }
}

// MARK: - The pump's own clock

public enum PumpClock {
    /// The pump keeps local time. `utcOffsetSecs` is the offset the engine was
    /// configured with.
    public static func utcMillis(localSeconds: UInt64, utcOffsetSecs: Int32) -> UInt64 {
        let shifted = Int64(localSeconds) - Int64(utcOffsetSecs)
        return UInt64(Swift.max(0, shifted)) * 1000
    }

    /// Absolute difference between the pump's clock and ours, in seconds.
    public static func drift(
        localSeconds: UInt64,
        utcOffsetSecs: Int32,
        nowUnixMillis: UInt64
    ) -> TimeInterval {
        let pump = utcMillis(localSeconds: localSeconds, utcOffsetSecs: utcOffsetSecs)
        let difference = pump > nowUnixMillis ? pump - nowUnixMillis : nowUnixMillis - pump
        return TimeInterval(difference) / 1000
    }
}

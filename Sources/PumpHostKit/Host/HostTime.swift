import Foundation

// Host time. The ABI carries bare milliseconds — `handleTimeout(nowMillis:)`,
// `handleWallClock(unixMillis:)`, `pollTimeout()` — so these two types are the
// host's own, not a second copy of anything the bindings declare. They exist
// so the harness can run the real loop on virtual time.

/// Monotonic host time, in milliseconds. Not wall-clock: only differences are
/// meaningful.
public struct MonotonicTime: Hashable, Comparable, Sendable {
    public let milliseconds: UInt64
    public init(milliseconds: UInt64) { self.milliseconds = milliseconds }
    public static let zero = MonotonicTime(milliseconds: 0)

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.milliseconds < rhs.milliseconds }

    public func advanced(by interval: TimeInterval) -> MonotonicTime {
        MonotonicTime(milliseconds: milliseconds &+ UInt64(max(0, interval * 1000)))
    }
}

/// Wall-clock time as Unix milliseconds, for the engine's clock handling.
public struct UTCTime: Hashable, Comparable, Sendable {
    public let unixMilliseconds: UInt64
    public init(unixMilliseconds: UInt64) { self.unixMilliseconds = unixMilliseconds }

    public init(_ date: Date) {
        self.init(unixMilliseconds: UInt64(max(0, date.timeIntervalSince1970 * 1000)))
    }

    public var date: Date { Date(timeIntervalSince1970: Double(unixMilliseconds) / 1000) }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.unixMilliseconds < rhs.unixMilliseconds }
}

/// Host time. Separated out so the harness can run on virtual time.
public protocol HostClock: Sendable {
    var now: MonotonicTime { get }
    var wallClock: UTCTime { get }

    /// Wait until host time reaches `deadline`.
    ///
    /// A driver that has to line up with the clock — setting a pump's time on
    /// a second boundary is the plain case — asks the host to wait rather
    /// than busy-polling. On virtual time this jumps; on real time it sleeps.
    func sleep(until deadline: MonotonicTime) async
}

public extension HostClock {
    func sleep(until deadline: MonotonicTime) async {
        let delta = Int64(deadline.milliseconds) - Int64(now.milliseconds)
        guard delta > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(delta) * 1_000_000)
    }
}

public struct SystemClock: HostClock {
    private let origin = Date()
    public init() {}

    public var now: MonotonicTime {
        MonotonicTime(milliseconds: UInt64(max(0, -origin.timeIntervalSinceNow) * 1000))
    }

    public var wallClock: UTCTime { UTCTime(Date()) }
}

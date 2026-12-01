import Foundation

/// Watching a link that is up, so a command is not what discovers it is not.
public struct LinkSupervisor {
    /// What the transport should do now.
    public enum Decision: Equatable {
        /// Nothing.
        case wait
        /// Ask the link for a sign of life.
        case probe
        /// Take the link down.
        case drop(Reason)
    }

    /// Why a link was given up, so a log says something a reader can act on.
    public enum Reason: Equatable {
        /// A probe went out and nothing came back before the next was due.
        case probeUnanswered
        /// The probe came back as an error.
        case probeFailed
        /// The link has been up longer than it is kept.
        case tooOld
    }

    public struct Settings: Equatable, Sendable {
        /// How often an idle link is probed.
        public var probeInterval: TimeInterval?
        /// How long a link is kept before it is replaced on purpose.
        public var maximumAge: TimeInterval?

        public init(probeInterval: TimeInterval? = nil, maximumAge: TimeInterval? = nil) {
            self.probeInterval = probeInterval
            self.maximumAge = maximumAge
        }

        /// Watch nothing, which is the default until watching has been shown
        /// to help rather than hurt.
        public static let off = Settings()
    }

    private let settings: Settings
    private var upSince: Date?
    private var lastProbeAt: Date?
    private var probeOutstanding = false
    private var busy = false
    /// A drop this supervisor asked for, still waiting for the disconnect it
    /// causes.
    private var dropsAwaitingDisconnect = 0

    public init(settings: Settings = .off) {
        self.settings = settings
    }

    /// Whether anything is being watched at all.
    public var isWatching: Bool { settings.probeInterval != nil || settings.maximumAge != nil }

    /// A link came up and is usable — after discovery, not at connect.
    public mutating func linkCameUp(at now: Date) {
        upSince = now
        lastProbeAt = now
        probeOutstanding = false
    }

    /// The link went down, however that happened.
    public mutating func linkWentDown() -> Bool {
        upSince = nil
        lastProbeAt = nil
        probeOutstanding = false
        guard dropsAwaitingDisconnect > 0 else { return false }
        dropsAwaitingDisconnect -= 1
        return true
    }

    /// An operation started.
    public mutating func operationStarted() { busy = true }

    public mutating func operationFinished() { busy = false }

    /// The probe answered.
    public mutating func probeAnswered(failed: Bool) -> Decision {
        probeOutstanding = false
        guard failed, upSince != nil else { return .wait }
        return drop(.probeFailed)
    }

    /// Time passed.
    public mutating func tick(at now: Date) -> Decision {
        guard let upSince, !busy else { return .wait }

        if let age = settings.maximumAge, now.timeIntervalSince(upSince) >= age {
            return drop(.tooOld)
        }
        guard let interval = settings.probeInterval else { return .wait }
        guard let last = lastProbeAt, now.timeIntervalSince(last) >= interval else { return .wait }

        if probeOutstanding {
            // The previous probe never came back, and a whole interval has
            // gone by.
            return drop(.probeUnanswered)
        }
        lastProbeAt = now
        probeOutstanding = true
        return .probe
    }

    private mutating func drop(_ reason: Reason) -> Decision {
        upSince = nil
        lastProbeAt = nil
        probeOutstanding = false
        dropsAwaitingDisconnect += 1
        return .drop(reason)
    }
}

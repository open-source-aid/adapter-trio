import Foundation
import AdapterTrio
import SwiftUI

/// The settings screen's state: what the pump last said, and the one
/// destructive action this driver has.
///
/// The other kits' settings screens offer rather more — suspend, resume,
/// manual temp basal, insulin type, time sync. None of those are here yet,
/// and the reason is not taste: the delivery commands belong to the LoopKit
/// `PumpManager` the app adapter owns, and that is being written separately.
/// What this screen does offer is everything that can be answered from the
/// host alone: status, and removing the pairing.
@MainActor public final class YpsoSettingsViewModel: ObservableObject {
    @Published public private(set) var snapshot: YpsoPumpSnapshot
    @Published public var isConfirmingUnpair = false
    @Published public private(set) var isUnpairing = false
    /// A refusal from `unpair`, in the error's own words.
    @Published public private(set) var refusal: String?

    private let pump: any YpsoPumpUIDriver
    private let onUnpaired: @MainActor () -> Void
    /// Internal rather than private so the tests can await them.
    private(set) var watchTask: Task<Void, Never>?
    private(set) var unpairTask: Task<Void, Never>?

    public init(
        pump: any YpsoPumpUIDriver,
        snapshot: YpsoPumpSnapshot = YpsoPumpSnapshot(engineState: .loading),
        onUnpaired: @escaping @MainActor () -> Void = {}
    ) {
        self.pump = pump
        self.snapshot = snapshot
        self.onUnpaired = onUnpaired
    }

    deinit { watchTask?.cancel() }

    // MARK: Rows

    public var pumpName: String { pump.driverInfo?.name ?? "YpsoPump" }

    public var isPaired: Bool { snapshot.isPaired }

    /// How often the pump is polled for its status, in seconds.
    @Published public var statusRefreshInterval: TimeInterval = 10
    public var statusRefreshChoices: [TimeInterval] { pump.statusRefreshChoices }

    public func loadStatusRefreshInterval() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.statusRefreshInterval = await self.pump.statusRefreshInterval
        }
    }

    public func applyStatusRefreshInterval(_ seconds: TimeInterval) {
        statusRefreshInterval = seconds
        Task { [pump] in await pump.setStatusRefreshInterval(seconds) }
    }

    /// Empty algorithm runs tolerated before the pump is handed back its own
    /// basal schedule.
    @Published public var basalFallbackCycles: Int = 3
    public var basalFallbackChoices: [Int] { pump.basalFallbackChoices }

    public func loadBasalFallbackCycles() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.basalFallbackCycles = await self.pump.basalFallbackCycles
        }
    }

    public func applyBasalFallbackCycles(_ count: Int) {
        basalFallbackCycles = count
        Task { [pump] in await pump.setBasalFallbackCycles(count) }
    }

    /// Reading the pump's whole log, or what the last read found.
    @Published public var logSync: String?

    public func syncPumpLog() {
        logSync = String(localized: "Syncing…", bundle: .module)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.logSync = await self.pump.syncPumpLog()
        }
    }

    /// What to say when there is no pairing. Said plainly, in one line, in
    /// place of a screen of empty rows.
    public var unpairedStatement: String {
        String(
            localized: """
            This pump is not paired. Import a pairing made with another app, or pair the pump \
            from setup, to set it up.
            """,
            bundle: .module,
            comment: "Shown on the settings screen when no session has been imported"
        )
    }

    public var engineStateText: String { snapshot.engineState.ypsoDescription }

    public var serialText: String {
        snapshot.serial.map(YpsoFormat.serial) ?? YpsoFormat.noValue
    }

    public var modeText: String {
        snapshot.status?.therapy.mode.ypsoDescription ?? YpsoFormat.noValue
    }

    public var basalText: String {
        snapshot.status?.therapy.basal.ypsoDescription ?? YpsoFormat.noValue
    }

    public var bolusText: String {
        snapshot.status?.therapy.bolus.ypsoDescription ?? YpsoFormat.noValue
    }

    public var extendedBolusText: String {
        snapshot.status?.therapy.extended.ypsoDescription ?? YpsoFormat.noValue
    }

    public var reservoirText: String {
        guard let milliunits = snapshot.status?.reservoirMilliunits else { return YpsoFormat.noValue }
        return YpsoFormat.units(milliunits: milliunits)
    }

    public var batteryText: String {
        guard let percent = snapshot.status?.batteryPercent else { return YpsoFormat.noValue }
        return YpsoFormat.percent(percent)
    }

    public var lastCommunicationText: String {
        guard let date = snapshot.lastCommunication else { return YpsoFormat.noValue }
        return YpsoFormat.time(date)
    }

    public var alarms: [String] {
        (snapshot.status?.alarms ?? []).map(\.kind.ypsoDescription)
    }

    /// The pump may have delivered something and cannot say whether it did.
    /// Shown as a warning because the rule is that nothing retries on it.
    public var deliveryIsUncertain: Bool { snapshot.status?.deliveryUncertain ?? false }

    public var deliveryUncertainWarning: String {
        String(
            localized: """
            The pump could not confirm the last delivery. Check the pump itself before giving any \
            more insulin. Trio will not repeat the command on its own.
            """,
            bundle: .module,
            comment: "Warning shown when PumpStatus.deliveryUncertain is set"
        )
    }

    // MARK: Lifecycle

    public func start() {
        guard watchTask == nil else { return }
        watchTask = Task { [pump] in
            self.snapshot = await pump.snapshot()
            for await next in pump.snapshotUpdates() {
                if Task.isCancelled { break }
                self.snapshot = next
            }
        }
    }

    public func stop() {
        watchTask?.cancel()
        watchTask = nil
    }

    // MARK: Unpairing

    public func confirmUnpair() { isConfirmingUnpair = true }

    public func unpair() {
        guard !isUnpairing else { return }
        isUnpairing = true
        refusal = nil
        unpairTask = Task { [pump] in
            do {
                try await pump.unpair()
                self.snapshot = await pump.snapshot()
                self.isUnpairing = false
                self.onUnpaired()
            } catch {
                self.refusal = refusalText(for: error)
                self.isUnpairing = false
            }
        }
    }

    public func dismissRefusal() { refusal = nil }
}

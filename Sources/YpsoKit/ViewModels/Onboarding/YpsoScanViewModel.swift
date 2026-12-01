import Foundation
import AdapterTrio
import SwiftUI

/// The list of pumps found so far, and what happens when one is chosen.
///
/// It does no matching of its own. `matchAdvertisement` — the registry in the
/// bindings, over the driver's own `BleMatch` — has already decided that
/// everything arriving here is a pump this build can talk to. A view model
/// that re-checked the name would be a second, drifting copy of a rule the
/// driver declares, which is the thing this whole stack is arranged to avoid.
@MainActor public final class YpsoScanViewModel: ObservableObject {
    /// Found so far, in the order they were first seen. Re-advertisements of
    /// a pump already in the list update it in place rather than appending,
    /// so the rows do not move under the user's finger.
    @Published public private(set) var pumps: [DiscoveredPump] = []
    @Published public private(set) var isScanning = false
    /// The pump the user tapped, while `select` is in flight.
    @Published public private(set) var selecting: DiscoveredPump.ID?
    /// A refusal from `select`, in the error's own words.
    @Published public private(set) var refusal: String?
    /// True when no driver in this build claims this kind of pump, which is a
    /// different thing from "none found yet".
    @Published public private(set) var driverIsLinked = true

    private let pump: any YpsoPumpUIDriver
    private let onSelected: @MainActor (DiscoveredPump) -> Void
    /// Internal rather than private so the tests can await it; a view
    /// never touches it.
    private(set) var scanTask: Task<Void, Never>?
    private(set) var selectTask: Task<Void, Never>?

    public init(
        pump: any YpsoPumpUIDriver,
        onSelected: @escaping @MainActor (DiscoveredPump) -> Void
    ) {
        self.pump = pump
        self.onSelected = onSelected
        driverIsLinked = pump.driverInfo != nil
    }

    deinit { scanTask?.cancel() }

    /// What the driver calls itself, for the screen's subtitle.
    public var driverName: String? { pump.driverInfo?.name }

    public func startScanning() {
        guard scanTask == nil, driverIsLinked else { return }
        isScanning = true
        scanTask = Task { [pump] in
            for await found in pump.discoveredPumps() {
                if Task.isCancelled { break }
                self.record(found)
            }
            self.isScanning = false
        }
    }

    public func stopScanning() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        Task { [pump] in await pump.stopDiscovery() }
    }

    public func select(_ found: DiscoveredPump) {
        guard selecting == nil else { return }
        selecting = found.id
        refusal = nil
        selectTask = Task {
            do {
                try await pump.select(found)
                stopScanning()
                selecting = nil
                onSelected(found)
            } catch {
                refusal = refusalText(for: error)
                selecting = nil
            }
        }
    }

    public func dismissRefusal() { refusal = nil }

    private func record(_ found: DiscoveredPump) {
        if let index = pumps.firstIndex(where: { $0.id == found.id }) {
            pumps[index] = found
        } else {
            pumps.append(found)
        }
    }
}

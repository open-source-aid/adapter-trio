import AdapterTrio
import SwiftUI

/// The screens setup runs through. A Pendora hand-over is not one of them: it
/// is a drawer over whichever screen is showing.
public enum YpsoUIScreen: Hashable, Sendable {
    case scan
    case bonding
    case sessionImport
    case settings
    /// Nothing behind the handover drawer: the drawer is the whole screen.
    case handover
}

/// Setup, from an empty list of pumps to a paired one.
public struct YpsoSetupFlowView: View {
    @StateObject private var coordinator: YpsoSetupCoordinator
    private let onDone: (@MainActor () -> Void)?

    public init(
        pump: any YpsoPumpUIDriver,
        startingAt start: YpsoUIScreen = .scan,
        onComplete: @escaping @MainActor () -> Void = {},
        onRemoved: @escaping @MainActor () -> Void = {},
        onDone: (@MainActor () -> Void)? = nil
    ) {
        self.onDone = onDone
        _coordinator = StateObject(
            wrappedValue: YpsoSetupCoordinator(
                pump: pump,
                startingAt: start,
                onComplete: onComplete,
                onRemoved: onRemoved
            )
        )
    }

    public var body: some View {
        Group {
            // A hand-over is the whole surface: presenting it over the flow
            // would be a sheet inside a sheet.
            if coordinator.root == .handover, let prompt = coordinator.handover.prompt {
                PendoraConfirmView(model: coordinator.handover, prompt: prompt)
            } else {
                flow
            }
        }
        .task { await coordinator.begin() }
        .onOpenURL { url in coordinator.accept(url: url) }
    }

    private var flow: some View {
        NavigationStack(path: $coordinator.path) {
            screen(coordinator.root)
                .navigationDestination(for: YpsoUIScreen.self) { destination in screen(destination) }
        }
        .pendoraDrawer(coordinator.handover)
    }

    private func screen(_ screen: YpsoUIScreen) -> some View {
        stepView(screen)
            .toolbar {
                if let onDone {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(action: onDone) {
                            Text("Done", bundle: .module, comment: "Leave the pump setup flow")
                        }
                    }
                }
            }
    }

    @ViewBuilder private func stepView(_ screen: YpsoUIScreen) -> some View {
        switch screen {
        case .scan:
            YpsoScanView(viewModel: coordinator.scanViewModel)
        case .bonding:
            YpsoBondingView(viewModel: coordinator.bondingViewModel)
        case .sessionImport:
            YpsoSessionImportView(viewModel: coordinator.sessionImportViewModel)
        case .settings:
            YpsoSettingsView(viewModel: coordinator.settingsViewModel)
        case .handover:
            Color.clear
        }
    }

    public func accept(url: URL) {
        coordinator.accept(url: url)
    }
}

/// The flow's state: one view model per screen, the hand-over drawer, and the path.
@MainActor
public final class YpsoSetupCoordinator: ObservableObject {
    @Published public private(set) var root: YpsoUIScreen
    @Published public var path: [YpsoUIScreen] = []
    /// The pump's serial as this flow knows it. Not a secret: the pump advertises it.
    @Published public private(set) var pumpSerial: String?

    public let scanViewModel: YpsoScanViewModel
    public let bondingViewModel: YpsoBondingViewModel
    public let sessionImportViewModel: YpsoSessionImportViewModel
    public let settingsViewModel: YpsoSettingsViewModel
    public let handover: PendoraHandoverViewModel

    private let pump: any YpsoPumpUIDriver

    public init(
        pump: any YpsoPumpUIDriver,
        startingAt start: YpsoUIScreen = .scan,
        onComplete: @escaping @MainActor () -> Void = {},
        onRemoved: @escaping @MainActor () -> Void = {}
    ) {
        self.pump = pump
        root = start
        let navigate = NavigationBox()

        scanViewModel = YpsoScanViewModel(pump: pump) { found in
            navigate.serial(found.advertisedName)
            navigate.pumpChosen()
        }
        bondingViewModel = YpsoBondingViewModel(pump: pump) {
            navigate.bondSettled()
        }
        sessionImportViewModel = YpsoSessionImportViewModel(pump: pump) { imported in
            navigate.serialIsKnown(String(imported.serial))
            navigate.go(.settings)
            navigate.complete()
        }
        settingsViewModel = YpsoSettingsViewModel(pump: pump, onUnpaired: onRemoved)
        handover = PendoraHandoverViewModel(pump: pump) {
            navigate.go(.settings)
            navigate.complete()
        }

        navigate.bind(self, onComplete: onComplete)
    }

    // MARK: - Opening

    public func begin() async {
        await readSerial()
        await claimWaitingLink()
    }

    private func readSerial() async {
        guard pumpSerial == nil, let serial = await pump.snapshot().serial else { return }
        pumpSerial = String(serial)
    }

    func serialIsKnown(_ serial: String) {
        let trimmed = serial.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        pumpSerial = trimmed
    }

    // MARK: - Links

    /// Take the link the app is holding, if it is holding one. Claiming is
    /// destructive on the app's side, so this happens once per link.
    public func claimWaitingLink() async {
        guard let url = await pump.claimWaitingLink() else { return }
        open(url, asRoot: path.isEmpty)
    }

    public func accept(url: URL) {
        open(url, asRoot: false)
    }

    private func open(_ url: URL, asRoot: Bool) {
        if url.scheme?.lowercased() == "pendora" {
            handover.accept(link: url)
            // Nothing is scanned for — the bundle names the pump — so the
            // scan list must not sit behind the drawer.
            if asRoot || root == .scan { root = .handover }
            return
        }
        sessionImportViewModel.accept(link: url)
        if asRoot {
            root = .sessionImport
        } else {
            show(.sessionImport)
        }
    }

    // MARK: - Sequencing

    func show(_ screen: YpsoUIScreen) {
        if path.last == screen || (path.isEmpty && root == screen) { return }
        path.append(screen)
    }

    func pumpChosen() {
        Task { [pump] in
            if await pump.bondingState == .bonded {
                self.show(.sessionImport)
            } else {
                self.show(.bonding)
            }
        }
    }

    func bondSettled() {
        show(.sessionImport)
    }

    /// Only the digits of a name the pump broadcast in the clear.
    func carryForward(serialFrom advertisedName: String?) {
        guard let advertisedName else { return }
        let digits = advertisedName.filter(\.isNumber)
        guard !digits.isEmpty else { return }
        serialIsKnown(digits)
    }
}

@MainActor
private final class NavigationBox {
    private weak var coordinator: YpsoSetupCoordinator?
    private var onComplete: @MainActor () -> Void = {}

    func bind(_ coordinator: YpsoSetupCoordinator, onComplete: @escaping @MainActor () -> Void) {
        self.coordinator = coordinator
        self.onComplete = onComplete
    }

    func go(_ screen: YpsoUIScreen) { coordinator?.show(screen) }
    func serial(_ advertisedName: String?) { coordinator?.carryForward(serialFrom: advertisedName) }
    func pumpChosen() { coordinator?.pumpChosen() }
    func serialIsKnown(_ serial: String) { coordinator?.serialIsKnown(serial) }
    func bondSettled() { coordinator?.bondSettled() }
    func complete() { onComplete() }
}

#Preview("Setup flow") {
    YpsoSetupFlowView(pump: PreviewYpsoPump())
}

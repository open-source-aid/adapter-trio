//  TrioPumpManagerUI.swift
//
//  The `PumpManagerUI` half of the adapter: what Trio asks a pump manager for
//  when it has to show something. The screens themselves are `YpsoKitUI`'s;
//  this is the LoopKitUI-shaped wrapper around them, and it is the only file
//  in this package.
//
//  ## Why this is a package of its own
//
//  `LoopKitUI` cannot be built for macOS — see `Package.swift`, which has the
//  whole of the reasoning. `TrioPumpAdapter` keeps `swift build` and
//  `swift test` working on a developer machine, which is where its 27 tests
//  run, and this package is what Xcode builds for the app.
//
//  ## The shape, and where it came from
//
//  `MedtrumKitUICoordinator` and `DanaUICoordinator` are both a
//  `UINavigationController` conforming to `PumpManagerOnboarding` and
//  `CompletionNotifying`, holding a screen enum and pushing a
//  `DismissibleHostingController` per screen. That is what
//  `PumpConfig.PumpSetupView` — the `UIViewControllerRepresentable` on the
//  other side of `setupViewController` — knows how to drive, so this matches
//  it.
//
//  The one difference is where the sequencing lives. `YpsoKitUI` already has
//  the screen enum and the coordinator, as a `NavigationStack`, because that
//  package has no LoopKit dependency on purpose. So there is exactly one
//  hosting controller here, holding `YpsoSetupFlowView`, and this coordinator
//  owns the two LoopKitUI delegates and nothing else.
//
//  ## What this says that it cannot do
//
//  * **Setup is not pairing.** `pump-ypso` refuses `Command::Pair` as
//    unsupported: the only route to `Paired` is a session produced elsewhere
//    and imported. The flow ends at the import screen, the manager is
//    onboarded only once a pairing has actually been imported, and
//    `pumpStatusHighlight` says "No pairing imported" until then.
//  * **Delivery may be off in this build.** On a bindings build without
//    `--features delivery` the highlight says "Read Only" — status and
//    history work, nothing can be commanded. `TrioPumpStatusNotice` is where
//    that decision is made, in `TrioPumpAdapter`, so it is testable on a Mac.
//  * **The uncertainty recovery screen is still a placeholder.** The adapter
//    already refuses to resend after an `Outcome.unknown`; the screen that
//    shows a reconciled picture of what the pump actually did is not written.
//  * **No HUD.** `hudProvider` returns nil, which LoopKit allows, and there
//    is no pump artwork to ship yet.

#if os(iOS)

import LoopKit
import LoopKitUI
import SwiftUI
import TrioPumpAdapter
import UIKit
import YpsoKitUI

// `@preconcurrency`, and `@MainActor` on the three members that build a view
// controller: LoopKitUI declares them nonisolated because it predates strict
// concurrency, but every one of them is called from `PumpConfig.PumpSetupView`
// — a `UIViewControllerRepresentable`, whose `makeUIViewController` is
// `@MainActor` — and every one of them constructs a `UIViewController`, which
// is `@MainActor` too. A `@preconcurrency` conformance is what says that in
// Swift 6: the witnesses stay isolated, the compiler inserts the main-actor
// check at the boundary, and nothing is marked unchecked.
extension TrioPumpManager: @preconcurrency PumpManagerUI {
    public static var onboardingImage: UIImage? { nil }
    /// The pump's own artwork, from the UI module that owns the asset. Trio
    /// shows it on the pump screen and on the home status, so this one hook
    /// covers both.
    public var smallImage: UIImage? { YpsoArtwork.pumpPhoto }

    // MARK: - PumpStatusIndicator

    /// The states this driver is expected to be in, said rather than hidden.
    ///
    /// Every branch comes from `statusNotice`, which is in the adapter and is
    /// covered by its tests. Nothing is decided here.
    public var pumpStatusHighlight: PumpStatusHighlight? {
        switch statusNotice {
        case let .notPaired(message):
            return PumpStatusHighlight(
                localizedMessage: message,
                imageName: "exclamationmark.circle.fill",
                state: .critical
            )
        case .deliveryUncertain:
            return PumpStatusHighlight(
                localizedMessage: String(
                    localized: "Delivery Uncertain",
                    comment: "Status highlight after an Outcome.unknown"
                ),
                imageName: "exclamationmark.circle.fill",
                state: .critical
            )
        case .suspended:
            return PumpStatusHighlight(
                localizedMessage: String(
                    localized: "Insulin Suspended",
                    comment: "Status highlight while the pump is stopped"
                ),
                imageName: "pause.circle.fill",
                state: .warning
            )
        case .readOnly:
            return PumpStatusHighlight(
                localizedMessage: String(
                    localized: "Read Only",
                    comment: "Status highlight for a build without the delivery feature"
                ),
                imageName: "eye",
                state: .normalPump
            )
        case .none:
            return nil
        }
    }

    public var pumpLifecycleProgress: DeviceLifecycleProgress? { nil }
    public var pumpStatusBadge: DeviceStatusBadge? { nil }

    // MARK: - Setup and settings

    /// The setup flow, around a manager that is created here and handed to
    /// Trio only once there is a pairing to hand over.
    ///
    /// A manager cannot be created at all when the driver is not linked into
    /// this build — it has no engine to drive — so that case runs the same
    /// flow against `UnlinkedYpsoPump`, whose `driverInfo` is nil and whose
    /// scan screen therefore says this build cannot talk to this pump. It is
    /// the one honest thing to show, and it is not an empty list that might
    /// still fill.
    @MainActor
    public static func setupViewController(
        initialSettings _: PumpManagerSetupSettings,
        bluetoothProvider _: BluetoothProvider,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures _: Bool,
        prefersToSkipUserInteraction _: Bool,
        allowedInsulinTypes _: [InsulinType]
    ) -> SetupUIResult<PumpManagerViewController, PumpManagerUI> {
        .userInteractionRequired(TrioPumpUICoordinator(colorPalette: colorPalette))
    }

    @MainActor
    public func settingsViewController(
        bluetoothProvider _: BluetoothProvider,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures _: Bool,
        allowedInsulinTypes _: [InsulinType]
    ) -> PumpManagerViewController {
        TrioPumpUICoordinator(pumpManager: self, colorPalette: colorPalette)
    }

    @MainActor
    public func deliveryUncertaintyRecoveryViewController(
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures _: Bool
    ) -> (UIViewController & CompletionNotifying) {
        TrioPumpPlaceholderViewController(
            title: String(localized: "Delivery Uncertain", comment: "Recovery placeholder title"),
            message: String(
                localized: """
                A command was sent and the pump did not answer. Trio will not resend it. \
                Check the pump's own history before dosing again.
                """,
                comment: "Recovery placeholder body"
            ),
            colorPalette: colorPalette
        )
    }

    public func hudProvider(
        bluetoothProvider _: BluetoothProvider,
        colorPalette _: LoopUIColorPalette,
        allowedInsulinTypes _: [InsulinType]
    ) -> HUDProvider? { nil }

    public static func createHUDView(rawValue _: HUDProvider.HUDViewRawState) -> BaseHUDView? { nil }
}

// MARK: - The coordinator

/// One `UINavigationController` holding one hosting controller, plus the two
/// LoopKitUI delegates `PumpConfig.PumpSetupView` wires up.
///
/// Setup and settings are the same object in two modes, as they are in the
/// other two kits: `setupViewController` is called before a manager exists and
/// `settingsViewController` after, and both have to hand back a
/// `PumpManagerViewController`.
///
/// ## Why the two conformances are `@preconcurrency`
///
/// `UINavigationController` is `@MainActor`, and `PumpManagerOnboarding` and
/// `CompletionNotifying` are not isolated to anything: LoopKitUI predates
/// strict concurrency, exactly like the completion handlers `UncheckedSendable`
/// exists for in the adapter. In Swift 6 language mode that is a
/// `ConformanceIsolation` error.
///
/// `@preconcurrency` is the right answer rather than a silencer, because the
/// isolation it is suppressing is real and is already satisfied: both
/// protocols are a single `weak var` that Trio sets from the main thread
/// immediately after `setupViewController` returns (see
/// `PumpConfig.PumpSetupView`), and nothing in this file touches either
/// delegate off the main actor. Making the properties `nonisolated(unsafe)`
/// instead would drop the main-actor checking on everything they are used
/// from, which is the opposite of what is wanted.
public final class TrioPumpUICoordinator: UINavigationController, @preconcurrency PumpManagerOnboarding,
    @preconcurrency CompletionNotifying
{
    public weak var pumpManagerOnboardingDelegate: PumpManagerOnboardingDelegate?
    public weak var completionDelegate: CompletionDelegate?

    private let colorPalette: LoopUIColorPalette
    /// Nil only while setup is running against a build with no driver linked.
    private var pumpManager: TrioPumpManager?
    /// What the screens talk to: the manager when there is one, and the
    /// stand-in that refuses everything honestly when there is not.
    private let pump: any YpsoPumpUIDriver
    private let isSettings: Bool
    /// True once a pairing has been imported in this flow, so the manager is
    /// handed to Trio exactly once and only when it is worth having.
    private var didOnboard = false

    /// Setup: build a manager to import a pairing into.
    public convenience init(colorPalette: LoopUIColorPalette) {
        self.init(pumpManager: TrioPumpManager(rawState: [:]), colorPalette: colorPalette, isSettings: false)
    }

    /// Settings, for a manager Trio already has.
    public convenience init(pumpManager: TrioPumpManager, colorPalette: LoopUIColorPalette) {
        self.init(pumpManager: pumpManager, colorPalette: colorPalette, isSettings: true)
    }

    private init(pumpManager: TrioPumpManager?, colorPalette: LoopUIColorPalette, isSettings: Bool) {
        self.pumpManager = pumpManager
        self.colorPalette = colorPalette
        self.isSettings = isSettings
        pump = pumpManager ?? UnlinkedYpsoPump()
        super.init(navigationBarClass: UINavigationBar.self, toolbarClass: UIToolbar.self)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    override public func viewDidLoad() {
        super.viewDidLoad()
        // One navigation bar, not two. The flow is a `NavigationStack` with
        // its own bar, its own titles and its own back button, and it carries
        // its own "Done" (see `onDone` below), so this controller's bar would
        // be a second one stacked over it — the sheet-inside-a-sheet look
        // this screen is meant to be rid of. It stays a
        // `UINavigationController` because that is the shape
        // `PumpManagerViewController` is.
        setNavigationBarHidden(true, animated: false)
        // The host loop is not running until this is called, and the pairing
        // state stays `.loading` until it has read its slots.
        pumpManager?.start()
        setViewControllers([isSettings ? settingsScreen() : setupScreen()], animated: false)
    }

    /// The whole onboarding sequence, in one hosting controller.
    private func setupScreen() -> UIViewController {
        let view = YpsoSetupFlowView(
            pump: pump,
            onComplete: { [weak self] in self?.pairingImported() },
            onDone: { [weak self] in self?.finish() }
        )
        return hostingController(rootView: view)
    }

    /// Settings for a pump Trio already has — which is the *same* flow,
    /// entered at its settings step.
    ///
    /// It is one flow and not two stacks because a link can arrive for a pump
    /// that is already configured: a server key for a pump whose pairing was
    /// imported last week is an ordinary thing to be sent. The flow asks for
    /// a waiting link as it opens, and when there is one it opens at the
    /// import instead — against *this* manager, with its stored state and its
    /// keychain namespace, rather than starting onboarding again beside it.
    private func settingsScreen() -> UIViewController {
        let view = YpsoSetupFlowView(
            pump: pump,
            startingAt: .settings,
            // Nothing to onboard: Trio already has this manager, and an
            // import reaching it here changes the pairing it drives, not
            // whether Trio knows about it.
            onComplete: {},
            onRemoved: { [weak self] in self?.pumpRemoved() },
            onDone: { [weak self] in self?.finish() }
        )
        return hostingController(rootView: view)
    }

    /// A pairing was imported, so there is now a pump worth keeping.
    ///
    /// Both delegate calls happen here and not a step earlier: before an
    /// import there is no session, the engine cannot reach `.paired`, and a
    /// manager handed over then would be one Trio shows as a pump that can
    /// never answer.
    private func pairingImported() {
        guard let pumpManager, !didOnboard else { return }
        didOnboard = true
        pumpManagerOnboardingDelegate?.pumpManagerOnboarding(didCreatePumpManager: pumpManager)
        pumpManagerOnboardingDelegate?.pumpManagerOnboarding(didOnboardPumpManager: pumpManager)
    }

    /// The pairing was removed from the settings screen. `unpair()` has
    /// already erased the session slot; this is the half Trio owns.
    private func pumpRemoved() {
        guard let pumpManager else {
            completionDelegate?.completionNotifyingDidComplete(self)
            return
        }
        // This LoopKit has no deactivation callback; stopping delivery is the
        // whole of it, and the app drops the manager when we complete.
        pumpManager.prepareForDeactivation { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pumpManager = nil
                self.completionDelegate?.completionNotifyingDidComplete(self)
            }
        }
    }

    private func hostingController(rootView: some View) -> DismissibleHostingController<some View> {
        DismissibleHostingController(
            content: rootView,
            isModalInPresentation: false,
            colorPalette: colorPalette
        )
    }

    /// Leaving is always allowed. A pump with no pairing imported is a state,
    /// not an unfinished form: the user may have nothing to import yet, and
    /// the setup screen will be here when they do.
    private func finish() {
        completionDelegate?.completionNotifyingDidComplete(self)
    }
}

/// One screen, one message, one "Done". A stand-in, and shaped like one.
///
/// `@preconcurrency` for the same reason as on the coordinator above.
public final class TrioPumpPlaceholderViewController: UIViewController, @preconcurrency CompletionNotifying {
    public weak var completionDelegate: CompletionDelegate?

    private let message: String
    private let colorPalette: LoopUIColorPalette

    public init(title: String, message: String, colorPalette: LoopUIColorPalette) {
        self.message = message
        self.colorPalette = colorPalette
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("not supported") }

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let label = UILabel()
        label.text = message
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)

        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor)
        ])

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(done)
        )
    }

    @objc private func done() {
        completionDelegate?.completionNotifyingDidComplete(self)
    }
}

#endif

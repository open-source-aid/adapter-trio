import Foundation
import AdapterTrio
import SwiftUI

@MainActor public final class YpsoBondingViewModel: ObservableObject {
    @Published public private(set) var state: BondingState = .unknown
    /// True once `beginBonding` has been asked for, so the screen can stop
    /// offering the button it already took.
    @Published public private(set) var hasStarted = false

    private let pump: any YpsoPumpUIDriver
    private let onBonded: @MainActor () -> Void
    /// Internal rather than private so the tests can await it.
    private(set) var watchTask: Task<Void, Never>?

    public init(
        pump: any YpsoPumpUIDriver,
        onBonded: @escaping @MainActor () -> Void
    ) {
        self.pump = pump
        self.onBonded = onBonded
    }

    deinit { watchTask?.cancel() }

    /// Whether the user should be looking at the pump right now.
    public var isPairing: Bool { state.isPairing }

    public var isBonded: Bool { state == .bonded }

    public var failure: BondingFailure? {
        if case let .failed(reason) = state { return reason }
        return nil
    }

    public var title: String {
        switch state {
        case .unknown:
            return String(localized: "Ready to pair", bundle: .module, comment: "Bonding title: nothing has happened yet")
        case .pairing:
            return String(localized: "Enter the code shown on your pump", bundle: .module, comment: "Bonding title: pairing")
        case .bonded:
            return String(localized: "Paired with this phone", bundle: .module, comment: "Bonding title: bonded")
        case .failed:
            return String(localized: "Pairing did not finish", bundle: .module, comment: "Bonding title: failed")
        }
    }

    public var explanation: String {
        switch state {
        case .unknown:
            return String(
                localized: """
                iOS asks for the pairing code itself, and it only does so once the pump demands an \
                encrypted connection. This app cannot start that dialog directly and cannot tell \
                whether this phone is already paired with the pump.
                """,
                bundle: .module,
                comment: "Bonding explanation: before anything has been attempted"
            )
        case .pairing:
            return String(
                localized: """
                Your pump is showing a six-digit code on its own screen. Type that code into the \
                dialog iOS has put up. This app never sees the code and cannot type it for you.
                """,
                bundle: .module,
                comment: "Bonding explanation: while iOS shows its passkey dialog"
            )
        case .bonded:
            return String(
                localized: """
                The pump answered over an encrypted connection, which it can only do once pairing \
                has completed.
                """,
                bundle: .module,
                comment: "Bonding explanation: bonded"
            )
        case let .failed(reason):
            return Self.explanation(of: reason)
        }
    }

    /// One message per `BondingFailure`, and none of them claims to know more
    /// than CoreBluetooth said.
    public static func explanation(of failure: BondingFailure) -> String {
        switch failure {
        case .notCompleted:
            return String(
                localized: """
                iOS reported that pairing did not complete, and that is the whole of what it \
                reported. Dismissing the dialog, typing the wrong code, and letting the pump give \
                up waiting all arrive here as the same code: this app cannot tell them apart, so \
                it will not guess which one happened. Start pairing again and read the code off \
                the pump as you type it.
                """,
                bundle: .module,
                comment: "Bonding failure: notCompleted — cancelled, wrong code and timeout are indistinguishable"
            )
        case .peerForgotBond:
            return String(
                localized: """
                The pump no longer holds the pairing this phone still has. Open iOS Settings → \
                Bluetooth, forget the pump there, then pair again from here.
                """,
                bundle: .module,
                comment: "Bonding failure: the pump dropped its half of the bond"
            )
        case .tooManyPairedDevices:
            return String(
                localized: """
                This phone cannot store another Bluetooth pairing. Forget a device you no longer \
                use in iOS Settings → Bluetooth, then try again.
                """,
                bundle: .module,
                comment: "Bonding failure: the phone's pairing table is full"
            )
        case .linkLost:
            return String(
                localized: """
                The connection to the pump dropped while the dialog was up, which took the dialog \
                with it. Bring the pump closer and try again.
                """,
                bundle: .module,
                comment: "Bonding failure: the link dropped mid-pairing"
            )
        }
    }

    public func start() {
        guard watchTask == nil else { return }
        watchTask = Task { [pump] in
            self.state = await pump.bondingState
            // Already bonded when the screen opened.
            if self.state == .bonded { self.onBonded() }
            for await next in pump.bondingStates() {
                if Task.isCancelled { break }
                self.state = next
                if next == .bonded { self.onBonded() }
            }
        }
    }

    public func stop() {
        watchTask?.cancel()
        watchTask = nil
    }

    /// Provoke the pump into demanding an encrypted link, which is the only
    /// way an app can cause iOS to show its dialog.
    public func beginBonding() {
        hasStarted = true
        Task { [pump] in await pump.beginBonding() }
    }

    /// Whether the screen may offer to carry on without a confirmed bond.
    public var canContinueUnconfirmed: Bool { state == .unknown }

    public func continueUnconfirmed() {
        guard canContinueUnconfirmed else { return }
        onBonded()
    }

    public func retry() {
        hasStarted = false
        beginBonding()
    }
}

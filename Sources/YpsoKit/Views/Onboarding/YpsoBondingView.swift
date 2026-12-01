import AdapterTrio
import SwiftUI

/// Step two: let iOS pair with the pump.
///
/// This screen cannot collect the code and does not pretend to. iOS draws the
/// passkey dialog itself, over whatever is on screen, as soon as the pump
/// demands an encrypted connection — there is no API that hands an app the
/// number, and none that tells it the sheet went up. So what is here is
/// instructions and state: look at the pump, type what it shows, and then
/// read what the link did.
public struct YpsoBondingView: View {
    @ObservedObject var viewModel: YpsoBondingViewModel

    public init(viewModel: YpsoBondingViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            icon
                            Text(viewModel.title)
                                .font(.headline)
                        }
                        Text(viewModel.explanation)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 8)
                }

                if viewModel.isPairing {
                    Section {
                        Text(
                            "The code is on the pump's own screen, not in this app.",
                            bundle: .module,
                            comment: "Reminder of where the pairing code is shown"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            footer
        }
        .navigationTitle(Text("Pair with your pump", bundle: .module, comment: "Bonding screen title"))
        .onAppear { viewModel.start() }
        .onDisappear { viewModel.stop() }
    }

    @ViewBuilder  private var icon: some View {
        switch viewModel.state {
        case .unknown:
            Image(systemName: "lock")
        case .pairing:
            ProgressView().controlSize(.small)
        case .bonded:
            Image(systemName: "lock.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
        }
    }

    @ViewBuilder  private var footer: some View {
        switch viewModel.state {
        case .unknown:
            VStack(spacing: 8) {
                Button {
                    viewModel.beginBonding()
                } label: {
                    ActionButtonLabel(title: String(
                        localized: "Start pairing",
                        bundle: .module,
                        comment: "Button that provokes iOS into showing its pairing dialog"
                    ))
                }
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.hasStarted)

                // iOS cannot be asked whether this phone is already paired
                // with the pump, so a pump that was paired long ago looks
                // exactly like one that never was. This is the way past that,
                // and it is offered for `.unknown` only.
                if viewModel.canContinueUnconfirmed {
                    Button {
                        viewModel.continueUnconfirmed()
                    } label: {
                        Text(
                            "Already paired — continue",
                            bundle: .module,
                            comment: "Carry on past bonding when iOS cannot say whether a bond exists"
                        )
                        .font(.footnote)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        case .pairing:
            EmptyView()
        case .bonded:
            EmptyView()
        case .failed:
            Button {
                viewModel.retry()
            } label: {
                ActionButtonLabel(title: String(
                    localized: "Try again",
                    bundle: .module,
                    comment: "Button that restarts pairing after a failure"
                ))
            }
            .buttonStyle(.borderedProminent)
            .padding()
        }
    }
}

// MARK: - Previews

@MainActor private func bondingPreview(_ states: [BondingState], initial: BondingState = .unknown) -> YpsoBondingView {
    YpsoBondingView(
        viewModel: YpsoBondingViewModel(
            pump: PreviewYpsoPump(initialBonding: initial, bonding: states),
            onBonded: {}
        )
    )
}

#Preview("Not started") {
    NavigationStack { bondingPreview([]) }
}

#Preview("Pairing") {
    NavigationStack { bondingPreview([.pairing], initial: .pairing) }
}

#Preview("Bonded") {
    NavigationStack { bondingPreview([.bonded], initial: .bonded) }
}

#Preview("Failed: not completed") {
    NavigationStack { bondingPreview([.failed(.notCompleted)], initial: .failed(.notCompleted)) }
}

#Preview("Failed: pump forgot the bond") {
    NavigationStack { bondingPreview([.failed(.peerForgotBond)], initial: .failed(.peerForgotBond)) }
}

#Preview("Failed: too many paired devices") {
    NavigationStack {
        bondingPreview([.failed(.tooManyPairedDevices)], initial: .failed(.tooManyPairedDevices))
    }
}

#Preview("Failed: link lost") {
    NavigationStack { bondingPreview([.failed(.linkLost)], initial: .failed(.linkLost)) }
}

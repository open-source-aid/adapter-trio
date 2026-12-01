import SwiftUI

/// Pendora hand-over: one drawer, two phases. Confirm — a compact, dismissable sheet
/// proposing to add or replace a pump. Setting up — the same drawer rises to about two
/// thirds and locks while the offline key exchange runs, then succeeds or offers a retry.
public struct PendoraConfirmView: View {
    @ObservedObject private var model: PendoraHandoverViewModel
    private let prompt: PendoraPrompt

    public init(model: PendoraHandoverViewModel, prompt: PendoraPrompt) {
        self.model = model
        self.prompt = prompt
    }

    private var settingUp: Bool { model.settingUp }

    public var body: some View {
        HeroSheetFrame(
            // Sized to the landscape pump, not the tall hero box.
            overhang: 56,
            bottomInset: 0,
            heroGap: settingUp ? 14 : 10,
            dismissable: !model.locked,
            // Only while the exchange is in flight; a result sizes to its content.
            minFraction: model.locked ? 0.66 : nil,
            onClose: { model.cancel() },
            hero: { YpsoPumpPhoto().frame(width: 210, height: 116) }
        ) {
            switch prompt {
            case let .confirm(decision):
                if settingUp {
                    PairingStatusContent(
                        serial: decision.serial,
                        status: model.status,
                        onRetry: { model.retry() },
                        onDone: { model.cancel() }
                    )
                } else {
                    confirmPhase(decision)
                }
            case let .refused(message):
                refused(message)
            }
        }
    }

    private func confirmPhase(_ decision: PendoraDecision) -> some View {
        VStack(spacing: 16) {
            VStack(spacing: 8) {
                Text(decision.title).font(.title2.weight(.semibold))
                Text(decision.body).font(.subheadline).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)

            YpsoPumpIdentity(
                serial: decision.serial,
                replacing: decision.isReplace && decision.currentSerial != decision.serial
                    ? decision.currentSerial : nil
            )

            if decision.showsConfirm {
                Button { model.confirm() } label: {
                    Text(decision.confirmButton).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Button { model.cancel() } label: {
                    Text("OK", bundle: .module).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    private func refused(_ message: String) -> some View {
        VStack(spacing: 16) {
            Text("Couldn’t read this link", bundle: .module)
                .font(.title2.weight(.semibold))
            Text(message)
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button { model.cancel() } label: {
                Text("OK", bundle: .module).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
    }
}

public extension View {
    /// The hand-over drawer over whatever is showing.
    func pendoraDrawer(_ model: PendoraHandoverViewModel) -> some View {
        modifier(PendoraDrawer(model: model))
    }

    /// Nothing to present when no hand-over is in flight.
    @ViewBuilder
    func pendoraDrawer(_ model: PendoraHandoverViewModel?) -> some View {
        if let model { modifier(PendoraDrawer(model: model)) } else { self }
    }
}

struct PendoraDrawer: ViewModifier {
    @ObservedObject var model: PendoraHandoverViewModel

    func body(content: Content) -> some View {
        content.heroSheet(
            item: Binding(get: { model.prompt }, set: { if $0 == nil { model.cancel() } })
        ) { prompt in
            PendoraConfirmView(model: model, prompt: prompt)
        }
    }
}

import SwiftUI
#if canImport(UIKit)
    import UIKit
#endif

/// The pump artwork, for the places that cannot take a SwiftUI view.
///
/// One asset, one accessor: `smallImage` on the pump manager and the device
/// picker's row both come from here, so a build cannot show two different
/// pumps for the same device.
public enum YpsoArtwork {
    /// This module's resource bundle, for a caller that loads the asset itself.
    public static var bundle: Bundle { .module }

    #if canImport(UIKit)
        public static var pumpPhoto: UIImage? {
            UIImage(named: "YpsoPumpPhoto", in: .module, compatibleWith: nil)
        }
    #endif
}

/// The real YpsoPump on transparency (asset `YpsoPumpPhoto`, this module's bundle).
public struct YpsoPumpPhoto: View {
    public init() {}

    public var body: some View {
        Image("YpsoPumpPhoto", bundle: .module)
            .resizable()
            .scaledToFit()
            .accessibilityLabel(Text("YpsoPump", bundle: .module))
    }
}

/// The pump the flow is about: the serial, the model, and the pump it takes over from.
public struct YpsoPumpIdentity: View {
    let serial: String
    var replacing: String?
    var compact: Bool = false

    public init(serial: String, replacing: String? = nil, compact: Bool = false) {
        self.serial = serial
        self.replacing = replacing
        self.compact = compact
    }

    public var body: some View {
        VStack(spacing: compact ? 0 : 3) {
            Text(serial)
                .font(compact ? .title3.weight(.semibold) : .system(size: 30, weight: .bold))
                .monospacedDigit()
            if !compact {
                Text("YpsoPump", bundle: .module)
                    .font(.caption).fontWeight(.semibold)
                    .tracking(1).textCase(.uppercase)
                    .foregroundStyle(.secondary)
            }
            if let replacing {
                HStack(spacing: 5) {
                    Text("Replaces", bundle: .module, comment: "Precedes the serial of the pump being replaced")
                        .foregroundStyle(.secondary)
                    Text(replacing).fontWeight(.semibold).monospacedDigit()
                }
                .font(.subheadline)
                .padding(.top, compact ? 0 : 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, compact ? 4 : 8)
    }
}

public enum SetupStepState: Equatable { case done, active, pending, failed }

/// One step of a setup: the state is in the icon and its word, never colour alone.
struct SetupStepRow: View {
    let state: SetupStepState
    let label: String
    var hint: String?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            dot
                .frame(width: 22, height: 22)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.callout).fontWeight(state == .active ? .semibold : .regular)
                    .foregroundStyle(state == .pending ? .secondary : .primary)
                if let hint, state == .active {
                    Text(hint).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var dot: some View {
        switch state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20)).foregroundStyle(.tint)
        case .active:
            ProgressView().controlSize(.small)
        case .pending:
            Circle().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 2)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 20)).foregroundStyle(.red)
        }
    }
}

struct SetupStepList: View {
    struct Step: Identifiable {
        let id = UUID()
        let state: SetupStepState
        let label: String
        var hint: String?
    }

    let steps: [Step]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(steps) { SetupStepRow(state: $0.state, label: $0.label, hint: $0.hint) }
        }
    }

    /// The offline key exchange as steps. It runs as one call, so the list shows the task
    /// in order with the human step called out and marks that step on a failure.
    static func pairing(failed: Bool) -> [Step] {
        [
            Step(
                state: .done,
                label: String(localized: "Read the transfer", bundle: .module, comment: "Pairing step")
            ),
            Step(
                state: failed ? .failed : .active,
                label: String(localized: "Hand the key to the pump", bundle: .module, comment: "Pairing step"),
                hint: String(localized: "Keep the pump close and its screen awake.", bundle: .module, comment: "Pairing step hint")
            ),
            Step(
                state: .pending,
                label: String(localized: "Save the pairing", bundle: .module, comment: "Pairing step")
            )
        ]
    }
}

/// The key exchange's body — no hero of its own.
struct PairingStatusContent: View {
    let serial: String
    let status: PendoraHandoverStatus
    var onRetry: () -> Void
    var onDone: () -> Void

    private var failure: String? {
        if case let .failed(message, _) = status { return message }
        return nil
    }

    private var canRetry: Bool {
        if case let .failed(_, retry) = status { return retry }
        return false
    }

    var body: some View {
        if status == .done {
            VStack(spacing: 14) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 34)).foregroundStyle(.tint)
                Text("Pump ready", bundle: .module).font(.title2.weight(.semibold))
                Text("Your pump is set up and secured on this phone.", bundle: .module)
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(action: onDone) {
                    Text("Done", bundle: .module).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Group {
                    if failure == nil {
                        Text("Setting up security", bundle: .module)
                    } else {
                        Text("Couldn’t set up the pump", bundle: .module)
                    }
                }
                .font(.title2.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .center)

                YpsoPumpIdentity(serial: serial, compact: true)
                SetupStepList(steps: SetupStepList.pairing(failed: failure != nil))

                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(.secondary)
                    if canRetry {
                        Button(action: onRetry) {
                            Text("Try again", bundle: .module).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                    } else {
                        Button(action: onDone) {
                            Text("OK", bundle: .module).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered).controlSize(.large)
                    }
                }
            }
        }
    }
}

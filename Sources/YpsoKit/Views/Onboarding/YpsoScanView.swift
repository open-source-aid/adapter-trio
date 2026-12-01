import AdapterTrio
import SwiftUI

/// Step one: find the pump.
///
/// Every row here is an advertisement a linked driver claimed. The screen
/// applies no filter of its own — `matchAdvertisement` over the driver's own
/// `BleMatch` has already decided — so a pump that does not appear is one the
/// driver did not claim, which is a driver question and not a UI one.
public struct YpsoScanView: View {
    @ObservedObject var viewModel: YpsoScanViewModel

    public init(viewModel: YpsoScanViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        List {
            if viewModel.driverIsLinked {
                Section {
                    ForEach(viewModel.pumps) { pump in
                        Button {
                            viewModel.select(pump)
                        } label: {
                            row(for: pump)
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.selecting != nil)
                    }
                } header: {
                    HStack {
                        Text("Pumps found", bundle: .module, comment: "Scan screen section header")
                        Spacer()
                        if viewModel.isScanning {
                            ProgressView().controlSize(.small)
                        }
                    }
                } footer: {
                    Text(
                        "Hold the pump close to your phone and wake its screen so that it advertises itself.",
                        bundle: .module,
                        comment: "Scan screen footer"
                    )
                }
            } else {
                Section {
                    Text(
                        "This build of Trio has no YpsoPump driver linked, so it cannot look for one.",
                        bundle: .module,
                        comment: "Shown when the driver is not compiled into this build"
                    )
                }
            }
        }
        .navigationTitle(Text("Find your pump", bundle: .module, comment: "Scan screen title"))
        .onAppear { viewModel.startScanning() }
        .onDisappear { viewModel.stopScanning() }
        .alert(
            Text("This pump could not be selected", bundle: .module, comment: "Scan screen refusal alert title"),
            isPresented: Binding(
                get: { viewModel.refusal != nil },
                set: { if !$0 { viewModel.dismissRefusal() } }
            )
        ) {
            Button {
                viewModel.dismissRefusal()
            } label: {
                Text("OK", bundle: .module, comment: "Dismiss an alert")
            }
        } message: {
            if let refusal = viewModel.refusal { Text(refusal) }
        }
    }

    @ViewBuilder  private func row(for pump: DiscoveredPump) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(pump.advertisedName ?? String(
                    localized: "Unnamed pump",
                    bundle: .module,
                    comment: "A pump that advertised no name"
                ))
                Text(pump.variantName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if viewModel.selecting == pump.id {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Previews

#Preview("Scanning") {
    NavigationStack {
        YpsoScanView(viewModel: YpsoScanViewModel(pump: PreviewYpsoPump(), onSelected: { _ in }))
    }
}

#Preview("Nothing found yet") {
    NavigationStack {
        YpsoScanView(
            viewModel: YpsoScanViewModel(pump: PreviewYpsoPump(discovered: []), onSelected: { _ in })
        )
    }
}

#Preview("Driver not linked") {
    NavigationStack {
        YpsoScanView(
            viewModel: YpsoScanViewModel(
                pump: PreviewYpsoPump(driverInfo: nil, discovered: []),
                onSelected: { _ in }
            )
        )
    }
}

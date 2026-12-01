import AdapterTrio
import SwiftUI

/// What the pump last said, once it is set up, and the one destructive action
/// this driver has.
///
/// Laid out like the other kits' settings screens — status at the top,
/// details below, the removal at the bottom behind a confirmation — with one
/// difference that is worth naming rather than hiding: there is no suspend,
/// no resume, no manual temp basal and no insulin type here. Those belong to
/// the LoopKit `PumpManager`, which is being written separately, and a button
/// that cannot yet reach the pump would be worse than its absence.
public struct YpsoSettingsView: View {
    @ObservedObject var viewModel: YpsoSettingsViewModel

    private var refreshSection: some View {
        Section {
            Picker(
                String(localized: "Check the pump every", bundle: .module),
                selection: Binding(
                    get: { viewModel.statusRefreshInterval },
                    set: { viewModel.applyStatusRefreshInterval($0) }
                )
            ) {
                ForEach(viewModel.statusRefreshChoices, id: \.self) { seconds in
                    Text(Self.label(forSeconds: seconds)).tag(seconds)
                }
            }
        }
    }

    private var fallbackSection: some View {
        Section {
            Picker(
                String(localized: "Give basal back after", bundle: .module),
                selection: Binding(
                    get: { viewModel.basalFallbackCycles },
                    set: { viewModel.applyBasalFallbackCycles($0) }
                )
            ) {
                ForEach(viewModel.basalFallbackChoices, id: \.self) { count in
                    Text(
                        count == 0
                            ? String(localized: "No empty loops", bundle: .module)
                            : String(localized: "\(count) empty loops", bundle: .module)
                    ).tag(count)
                }
            }
        }
    }

    private var logSection: some View {
        Section {
            Button {
                viewModel.syncPumpLog()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Sync pump log", bundle: .module)
                    if let sync = viewModel.logSync {
                        Text(sync).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private static func label(forSeconds seconds: TimeInterval) -> String {
        seconds < 60
            ? String(localized: "\(Int(seconds)) seconds", bundle: .module)
            : String(localized: "\(Int(seconds / 60)) minutes", bundle: .module)
    }

    public init(viewModel: YpsoSettingsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        List {
            if viewModel.isPaired {
                statusSection
                refreshSection
                fallbackSection
                therapySection
                alarmsSection
                logSection
            } else {
                Section {
                    Text(viewModel.unpairedStatement)
                        .fixedSize(horizontal: false, vertical: true)
                    DetailRow(
                        label: String(localized: "Driver state", bundle: .module, comment: "Engine state row"),
                        value: viewModel.engineStateText
                    )
                }
            }

            removalSection
        }
        .navigationTitle(viewModel.pumpName)
        .onAppear {
            viewModel.start()
            viewModel.loadStatusRefreshInterval()
            viewModel.loadBasalFallbackCycles()
        }
        .onDisappear { viewModel.stop() }
        .confirmationDialog(
            Text("Remove this pump?", bundle: .module, comment: "Unpair confirmation title"),
            isPresented: $viewModel.isConfirmingUnpair,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                viewModel.unpair()
            } label: {
                Text("Remove pump", bundle: .module, comment: "Confirm unpairing")
            }
            Button(role: .cancel) {} label: {
                Text("Cancel", bundle: .module, comment: "Cancel button title")
            }
        } message: {
            Text(
                """
                The stored pairing will be erased from this phone. The pump keeps running on its \
                own settings, and you will need a new pairing to connect to it again.
                """,
                bundle: .module,
                comment: "What unpairing does"
            )
        }
        .alert(
            Text("This pump could not be removed", bundle: .module, comment: "Unpair refusal alert title"),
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

    @ViewBuilder  private var statusSection: some View {
        Section {
            if viewModel.deliveryIsUncertain {
                WarningCallout(
                    title: String(
                        localized: "Delivery not confirmed",
                        bundle: .module,
                        comment: "Title of the uncertain-delivery warning"
                    ),
                    message: viewModel.deliveryUncertainWarning
                )
            }
            DetailRow(
                label: String(localized: "Therapy", bundle: .module, comment: "Pump mode row"),
                value: viewModel.modeText
            )
            DetailRow(
                label: String(localized: "Reservoir", bundle: .module, comment: "Reservoir row"),
                value: viewModel.reservoirText
            )
            DetailRow(
                label: String(localized: "Battery", bundle: .module, comment: "Battery row"),
                value: viewModel.batteryText
            )
            DetailRow(
                label: String(localized: "Last communication", bundle: .module, comment: "Last comms row"),
                value: viewModel.lastCommunicationText
            )
            DetailRow(
                label: String(localized: "Driver state", bundle: .module, comment: "Engine state row"),
                value: viewModel.engineStateText
            )
        } header: {
            Text("Pump", bundle: .module, comment: "Status section header")
        }
    }

    @ViewBuilder  private var therapySection: some View {
        Section {
            DetailRow(
                label: String(localized: "Basal", bundle: .module, comment: "Basal row"),
                value: viewModel.basalText
            )
            DetailRow(
                label: String(localized: "Bolus", bundle: .module, comment: "Bolus row"),
                value: viewModel.bolusText
            )
            DetailRow(
                label: String(localized: "Extended bolus", bundle: .module, comment: "Extended bolus row"),
                value: viewModel.extendedBolusText
            )
            DetailRow(
                label: String(localized: "Serial", bundle: .module, comment: "Pump serial row"),
                value: viewModel.serialText
            )
        } header: {
            Text("Delivery", bundle: .module, comment: "Therapy section header")
        }
    }

    @ViewBuilder  private var alarmsSection: some View {
        if !viewModel.alarms.isEmpty {
            Section {
                ForEach(viewModel.alarms, id: \.self) { alarm in
                    Label(alarm, systemImage: "bell.badge")
                }
            } header: {
                Text("Alarms", bundle: .module, comment: "Alarms section header")
            }
        }
    }

    @ViewBuilder  private var removalSection: some View {
        Section {
            Button(role: .destructive) {
                viewModel.confirmUnpair()
            } label: {
                HStack {
                    Text("Remove pump", bundle: .module, comment: "Unpair button title")
                    Spacer()
                    if viewModel.isUnpairing { ProgressView().controlSize(.small) }
                }
            }
            .disabled(viewModel.isUnpairing)
        }
    }
}

// MARK: - Previews

@MainActor private func settingsPreview(_ snapshot: YpsoPumpSnapshot) -> YpsoSettingsView {
    YpsoSettingsView(
        viewModel: YpsoSettingsViewModel(
            pump: PreviewYpsoPump(snapshots: [snapshot]),
            snapshot: snapshot
        )
    )
}

#Preview("Paired") {
    NavigationStack { settingsPreview(PreviewYpsoPump.pairedSnapshot) }
}

#Preview("Not paired") {
    NavigationStack { settingsPreview(PreviewYpsoPump.unpairedSnapshot) }
}

#Preview("Alarming, delivery uncertain") {
    NavigationStack { settingsPreview(PreviewYpsoPump.alarmingSnapshot) }
}

#Preview("Key rejected") {
    NavigationStack { settingsPreview(YpsoPumpSnapshot(engineState: .keyRejected, serial: 10_045_678)) }
}

#Preview("Nothing reported yet") {
    NavigationStack {
        settingsPreview(YpsoPumpSnapshot(engineState: .paired, serial: 10_045_678))
    }
}

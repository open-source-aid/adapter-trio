import AdapterTrio
import SwiftUI
import UniformTypeIdentifiers

/// Step three: bring in a pairing that was made somewhere else.
///
/// One of the two routes to a paired engine. This one takes a session blob
/// another app produced, by link or by file, and changes nothing on the pump.
/// The other is `YpsoPairingView`, which agrees a new key with the pump
/// itself — and which needs what this screen files before it can run, so the
/// branch to it is offered from here.
///
/// Two things it will not do, both of which are deliberate:
///
/// - It never renders the pairing. Not the blob, not the link, not a
///   credential — only the fields of `ImportedSession`, which carries no way
///   back to any of them.
/// - On a refusal it shows the error's own sentence and stops. Those
///   sentences are uniform on purpose; see `RefusalText`.
public struct YpsoSessionImportView: View {
    @ObservedObject var viewModel: YpsoSessionImportViewModel

    public init(viewModel: YpsoSessionImportViewModel) {
        self.viewModel = viewModel
    }

    private static var sessionFileType: UTType {
        UTType(YpsoSessionImportViewModel.fileTypeIdentifier)
            ?? UTType(filenameExtension: YpsoSessionImportViewModel.fileExtension)
            ?? .data
    }

    public var body: some View {
        List {
            switch viewModel.stage {
            case .waiting:
                waiting
            case .importing:
                Section {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("Checking this pairing…", bundle: .module, comment: "Import in progress")
                    }
                }
            case let .imported(session):
                imported(session)
            case let .refused(message):
                refused(message)
            }
        }
        .navigationTitle(Text("Import a pairing", bundle: .module, comment: "Session import screen title"))
        .fileImporter(
            isPresented: $viewModel.isPickingFile,
            allowedContentTypes: [Self.sessionFileType]
        ) { result in
            viewModel.acceptPickedFile(result)
        }
    }

    @ViewBuilder  private var waiting: some View {
        Section {
            Text(
                """
                If this pump is already paired with another app, send that pairing here — either \
                by opening the link it gives you, or by picking the file it exports. This is the \
                quickest route, and it leaves the pump's key as it is.
                """,
                bundle: .module,
                comment: "Explains what importing a pairing is for"
            )
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        }

        Section {
            Button {
                viewModel.isPickingFile = true
            } label: {
                Label(
                    String(localized: "Choose a pairing file", bundle: .module, comment: "Open the file picker"),
                    systemImage: "doc"
                )
            }
        } footer: {
            Text(
                """
                A link opens this screen by itself when you tap it. A link also passes through the \
                system on its way here, so a pairing sent as a file stays in fewer places.
                """,
                bundle: .module,
                comment: "Footer explaining the two entry points"
            )
        }

    }

    @ViewBuilder  private func imported(_ session: ImportedSession) -> some View {
        Section {
            Label(
                String(localized: "Pairing imported", bundle: .module, comment: "Import succeeded"),
                systemImage: "checkmark.circle.fill"
            )
            .foregroundStyle(.green)
            DetailRow(
                label: String(localized: "Pump serial", bundle: .module, comment: "Serial of the imported pump"),
                value: YpsoFormat.serial(session.serial)
            )
        }

        if let warning = viewModel.exposureWarning {
            Section {
                WarningCallout(
                    title: String(
                        localized: "This pairing arrived as a link",
                        bundle: .module,
                        comment: "Title of the exposure warning"
                    ),
                    message: warning
                )
            }
        }
    }

    @ViewBuilder  private func refused(_ message: String) -> some View {
        Section {
            // The error's own sentence, whole. Nothing is added here, and
            // nothing may be: these messages are uniform so that a refusal
            // cannot be used to probe what was wrong with a pairing.
            Label(message, systemImage: "exclamationmark.triangle")
                .fixedSize(horizontal: false, vertical: true)
        }
        Section {
            Button {
                viewModel.reset()
            } label: {
                Text("Try another pairing", bundle: .module, comment: "Start over after a refused import")
            }
        }
    }
}

// MARK: - Previews

@MainActor private func sessionImportPreview(
    result: Result<ImportedSession, any Error>,
    stageIsResolved: Bool = true
) -> YpsoSessionImportView {
    let model = YpsoSessionImportViewModel(
        pump: PreviewYpsoPump(sessionResult: result),
        onImported: { _ in }
    )
    if stageIsResolved {
        model.accept(link: URL(string: "trio://pump-session")!)
    }
    return YpsoSessionImportView(viewModel: model)
}

#Preview("Waiting") {
    NavigationStack {
        sessionImportPreview(result: .success(PreviewYpsoPump.sessionFixture), stageIsResolved: false)
    }
}

#Preview("Imported from a link") {
    NavigationStack { sessionImportPreview(result: .success(PreviewYpsoPump.sessionFixture)) }
}

#Preview("Imported from a file") {
    NavigationStack { sessionImportPreview(result: .success(PreviewYpsoPump.sessionFromFileFixture)) }
}

#Preview("Refused: not a pairing") {
    NavigationStack { sessionImportPreview(result: .failure(SessionImportError.notASession)) }
}

#Preview("Refused: damaged") {
    NavigationStack { sessionImportPreview(result: .failure(SessionImportError.corrupt)) }
}

#Preview("Refused: already used") {
    NavigationStack { sessionImportPreview(result: .failure(SessionImportError.alreadyImported)) }
}

#Preview("Refused: engine did not pair") {
    NavigationStack {
        sessionImportPreview(result: .failure(SessionImportError.engineDidNotPair(.unpaired)))
    }
}

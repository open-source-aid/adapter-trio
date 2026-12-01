import Foundation
import AdapterTrio
import SwiftUI

/// Importing a pairing that was made somewhere else.
///
/// This is an intake, not a wizard: a pairing produced elsewhere — today by
/// Rockit — arrives as a link or a file and is validated, stored, confirmed.
/// It is one of the two routes to a paired engine. The other is the Pendora
/// hand-over drawer, which runs `Command.pair` against a key from Pendora and
/// needs what *this* screen files before it can start.
///
/// Two rules it keeps, both of which look like missing features:
///
/// 1. **A failure shows the error's own sentence and nothing else.** Those
///    sentences are uniform on purpose, and the uniformity is the security
///    property. See `RefusalText`.
/// 2. **A success shows the serial and the exposure warning.** Never the
///    blob, never the link, never a credential. `ImportedSession` is built so
///    that there is no way back to any of those from what it carries, and
///    this view model renders only its fields.
@MainActor public final class YpsoSessionImportViewModel: ObservableObject {
    public enum Stage: Equatable {
        /// Nothing offered yet: the screen explains how a pairing gets here.
        case waiting
        case importing
        /// It worked. This is all that may be shown of it.
        case imported(ImportedSession)
        /// It did not. The string is the error's own description, unchanged.
        case refused(String)
    }

    @Published public private(set) var stage: Stage = .waiting
    /// True while a file picker should be on screen.
    @Published public var isPickingFile = false

    private let pump: any YpsoPumpUIDriver
    private let onImported: @MainActor (ImportedSession) -> Void
    /// Internal rather than private so the tests can await it.
    private(set) var importTask: Task<Void, Never>?

    public init(
        pump: any YpsoPumpUIDriver,
        onImported: @escaping @MainActor (ImportedSession) -> Void
    ) {
        self.pump = pump
        self.onImported = onImported
    }

    /// The file type a `fileImporter` should offer. Declared by the host, not
    /// invented here.
    public static var fileExtension: String { SessionFileType.fileExtension }
    public static var fileTypeIdentifier: String { SessionFileType.typeIdentifier }

    public var isImporting: Bool { stage == .importing }

    public var imported: ImportedSession? {
        if case let .imported(session) = stage { return session }
        return nil
    }

    public var refusal: String? {
        if case let .refused(message) = stage { return message }
        return nil
    }

    /// What the user must be told about how this pairing arrived, or nil when
    /// there is nothing to say. The words are `SessionExposure`'s own.
    public var exposureWarning: String? { imported?.exposure?.description }

    /// A link the operating system handed over.
    public func accept(link: URL) {
        start(.link(link))
    }

    /// A file the user picked.
    public func accept(file: URL) {
        start(.file(file))
    }

    /// The result of a `fileImporter`, in one call.
    public func acceptPickedFile(_ result: Result<URL, any Error>) {
        switch result {
        case let .success(url):
            accept(file: url)
        case let .failure(error):
            stage = .refused(refusalText(for: error))
        }
    }

    /// Back to the start, after a refusal the user has read.
    public func reset() { stage = .waiting }

    private func start(_ source: SessionImportSource) {
        guard stage != .importing else { return }
        stage = .importing
        importTask = Task { [pump] in
            do {
                let session = try await pump.importSession(from: source)
                self.stage = .imported(session)
                self.onImported(session)
            } catch {
                // The error's own description, whole and unextended. Adding a
                // reason here would undo the uniformity these errors are
                // written to have.
                self.stage = .refused(refusalText(for: error))
            }
        }
    }
}

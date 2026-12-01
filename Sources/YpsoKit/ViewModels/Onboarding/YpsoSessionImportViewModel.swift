import Foundation
import AdapterTrio
import SwiftUI

@MainActor public final class YpsoSessionImportViewModel: ObservableObject {
    public enum Stage: Equatable {
        case waiting
        case importing
        case imported(ImportedSession)
        case refused(String)
    }

    @Published public private(set) var stage: Stage = .waiting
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

    /// The file type a `fileImporter` should offer.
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
    /// there is nothing to say.
    public var exposureWarning: String? { imported?.exposure?.description }

    public func accept(link: URL) {
        start(.link(link))
    }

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
                // The error's own description, whole and unextended.
                self.stage = .refused(refusalText(for: error))
            }
        }
    }
}

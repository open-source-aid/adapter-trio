import Foundation

/// The sentence a refusal is allowed to show.
public func refusalText(for error: any Error) -> String {
    switch error {
    case let error as SessionImportError: return error.description
    case let error as ServerKeyImportError: return error.description
    case let error as SessionTransferError: return error.description
    case let error as DriverSelectionError: return error.description
    default: return String(localized: "This could not be read.")
    }
}

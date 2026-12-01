import CryptoKit
import Foundation

// How a session gets *to* the host: a link the operating system hands us, or
// a file the user picks. Neither decides anything — both produce a candidate
// blob, and `SessionImport` is the only thing that says yes.
//
// The wire format is behind a protocol because it is not settled: the tool
// that produces these pairings is being written in parallel. One
// implementation ships today; a second one is a type, not a rewrite.

/// Why a candidate could not even be read out of its carrier.
///
/// Like `SessionImportError`, no case quotes the payload: a malformed link is
/// still a link that may carry a real key.
public enum SessionTransferError: Error, Hashable, Sendable, CustomStringConvertible {
    /// Not one of ours: wrong scheme, wrong host, or not a URL at all.
    case notASessionLink
    /// Ours, with no payload on it.
    case missingPayload
    /// A payload that is not in the encoding this format uses.
    case malformedPayload
    /// A format version this build does not read.
    case unsupportedFormat(String)
    /// Far larger than any session, so it is not read at all.
    case tooLarge(bytes: Int)
    /// A parameter this format does not define. Refused rather than ignored:
    /// the format version is how this grows.
    case unexpectedParameter(String)

    public var description: String {
        switch self {
        case .notASessionLink: return "this link is not a pump pairing"
        case .missingPayload: return "this pairing link carries no pairing"
        case .malformedPayload: return "this pairing link is damaged"
        case let .unsupportedFormat(version): return "pairing link format \(version) is not supported"
        case let .tooLarge(bytes): return "this pairing is \(bytes) bytes, far more than a pairing can be"
        case let .unexpectedParameter(name): return "this pairing link carries an unexpected \(name)"
        }
    }
}

/// One wire format for moving a session between apps.
///
/// Implementations do no validation beyond their own encoding: what they
/// produce is a *candidate*, and `SessionImport.inspect` is what judges it.
/// They must never log, echo or re-serialise the payload.
public protocol SessionTransferFormat: Sendable {
    /// What this format calls itself, for a diagnostic that names no bytes.
    var name: String { get }

    /// The candidate a URL carries.
    func blob(from url: URL) throws -> SecretBytes

    /// The candidate a file's contents carry.
    func blob(fromFileContents contents: Data) throws -> SecretBytes
}

/// The file a document picker returns.
///
/// One extension and one type identifier, declared here so the app, the
/// picker and the exporter cannot disagree. The type conforms to
/// `public.data` and nothing else: it is opaque bytes, and a session is not
/// something another app should be able to preview, index or quick-look.
public enum SessionFileType {
    public static let fileExtension = "trio-session"
    /// Declare this in the app's `Info.plist` under `UTImportedTypeDeclarations`
    /// (or `UTExportedTypeDeclarations` once it is ours), conforming to
    /// `public.data`, with this extension.
    public static let typeIdentifier = "org.nightscout.trio.pump-session"
}

// A link parser belongs in the driver, not here: two platforms would write
// the same base64url decoder, the same bounds and the same refusals, and a
// second implementation of a secret format is a second way to get it wrong.
// `SessionTransferFormat` is the seam; the conformer is Rust, across the ABI.

public actor SessionLinkIntake {
    private let format: any SessionTransferFormat
    private let importer: SessionImport
    private let once: OneShotLinks

    /// - Parameter once: share one with the other link intakes in the app and
    ///   a link that carried two kinds of secret is still burned once.
    public init(
        format: any SessionTransferFormat,
        importer: SessionImport,
        once: OneShotLinks = OneShotLinks()
    ) {
        self.format = format
        self.importer = importer
        self.once = once
    }

    /// Read a link, import what it carries, and burn the link.
    ///
    /// A link is marked used as soon as it is *accepted*, not when it
    /// succeeds — a link that failed validation is a link that has still been
    /// seen, and retrying it cannot turn a corrupt blob into a good one.
    /// A link refused before it was read (not ours, malformed) is not burned,
    /// because nothing was imported and the user may simply have opened the
    /// wrong thing.
    @discardableResult
    public func accept(
        _ url: URL,
        expecting identity: PumpIdentity? = nil
    ) async throws -> ImportedSession {
        guard await !once.hasConsumed(url) else { throw SessionImportError.alreadyImported }

        let blob = try format.blob(from: url)
        await once.burn(url)
        return try await importer.import(blob, expecting: identity, origin: .deeplink)
    }

    /// Whether this link has already been through `accept`.
    public func hasConsumed(_ url: URL) async -> Bool {
        await once.hasConsumed(url)
    }

    static func fingerprint(of url: URL) -> Data { OneShotLinks.fingerprint(of: url) }
}

/// The "once, and then never again" half of a link intake, on its own so the
/// pairing link and the session link share one.
///
/// A link that carried a secret has already been copied by things this app
/// does not control — logs, the pasteboard, history, a keyboard cache. The one
/// rule still worth anything is that it works exactly once, so a copy lifted
/// out of any of those cannot be replayed.
///
/// What it remembers is a SHA-256 of the link text, not the link: this actor
/// holds nothing that can be turned back into a key or a password. It
/// remembers for the life of the process, which is as long as a link is
/// reachable from outside anyway.
public actor OneShotLinks {
    private var consumed: Set<Data> = []

    public init() {}

    public func hasConsumed(_ url: URL) -> Bool { consumed.contains(Self.fingerprint(of: url)) }
    public func hasConsumed(_ text: String) -> Bool { consumed.contains(Self.fingerprint(of: text)) }

    /// Mark a link used. Idempotent, and it never says whether it was new:
    /// the caller asked first.
    public func burn(_ url: URL) { consumed.insert(Self.fingerprint(of: url)) }
    public func burn(_ text: String) { consumed.insert(Self.fingerprint(of: text)) }

    static func fingerprint(of url: URL) -> Data { fingerprint(of: url.absoluteString) }

    static func fingerprint(of text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }
}

/// Reading a session out of a file the user picked.
///
/// The bytes-to-candidate half only: the picker itself is the app's, and
/// `SessionFileType` is what the two agree on. Security-scoped access is the
/// caller's to open and close — this takes the bytes it was given.
public struct SessionFileIntake: Sendable {
    private let format: any SessionTransferFormat
    private let importer: SessionImport

    public init(format: any SessionTransferFormat, importer: SessionImport) {
        self.format = format
        self.importer = importer
    }

    @discardableResult
    public func accept(
        contents: Data,
        expecting identity: PumpIdentity? = nil
    ) async throws -> ImportedSession {
        let blob = try format.blob(fromFileContents: contents)
        return try await importer.import(blob, expecting: identity, origin: .file)
    }
}

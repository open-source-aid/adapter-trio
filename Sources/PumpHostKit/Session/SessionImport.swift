import Foundation

// Importing a pairing produced somewhere else.
//
// Some drivers cannot pair a device. `pump-ypso` is one: `Command.pair` is
// refused as unsupported, and the only route to `EngineState.paired` is a
// session blob the host has written to `Slot.session` — the engine loads it,
// asks the host to unwrap it, and is paired. Both halves of that, the store
// and the keystore, already belong to the host, so importing a pairing needs
// nothing from the driver that is not already in `HostServices`.
//
// What it does need is a check. The blob is a secret format with a checksum
// and a version, and a host that writes an unchecked one has written
// something an engine will silently refuse to load — or, worse, something
// that commands the wrong pump. That check is the driver's own parser,
// reached through `SessionBlobValidator`; this file never parses a blob.
//
// ## What is in a blob, and what that costs
//
// A session blob carries a 32-byte session key and the device's
// authorisation password. Nothing here logs one, puts one in an error, or
// writes one anywhere but the slot the driver declared `.secret`. The only
// value that leaves this file is a `ImportedSession`: serial, address,
// version and the credential *codes*, which is what a user interface needs to
// say which pump was imported.

/// Which pump the user said they were importing, to check the blob against.
///
/// Everything is optional: a host that has not yet scanned knows neither.
/// A field that is nil is not checked — this is a guard against importing the
/// *wrong* pairing, not an authentication of the blob.
public struct PumpIdentity: Sendable, Hashable {
    public var serial: UInt32?
    /// The six-byte BLE address, as the ABI carries one.
    public var address: Data?

    public init(serial: UInt32? = nil, address: Data? = nil) {
        self.serial = serial
        self.address = address
    }
}

/// Where a candidate session came from. It decides nothing about validity —
/// it decides what the user has to be told afterwards.
public enum SessionOrigin: Sendable, Hashable {
    /// Typed, pasted or produced inside the app.
    case inApp
    /// A URL the operating system handed us.
    case deeplink
    /// A file the user picked.
    case file
}

/// Something the user has to be told about how this pairing arrived.
public enum SessionExposure: Sendable, Hashable, CustomStringConvertible {
    /// The pairing travelled as a URL, so it has already passed through the
    /// operating system before this code ever saw it.
    case travelledThroughTheSystem

    public var description: String {
        switch self {
        case .travelledThroughTheSystem:
            return """
            This pairing arrived as a link, so it has already passed through the system: \
            device logs, the pasteboard, browser history and possibly a third-party keyboard \
            may hold a copy. Nothing on this phone can take those copies back. Anyone holding \
            one can command this pump — if the link may have been seen by someone else, pair \
            the pump again to replace it.
            """
        }
    }
}

/// A pairing that was imported, as a user interface may show it.
///
/// Deliberately not the blob: there is no key and no password here, and
/// there is no way back to either from these fields.
public struct ImportedSession: Sendable, Hashable {
    public let serial: UInt32
    /// Six raw bytes, the way the ABI carries an address.
    public let address: Data
    public let version: UInt8
    public let keyless: Bool
    /// The leading byte of each credential code — a probe letter, not a
    /// credential.
    public let credentialCodes: [UInt8]
    public let origin: SessionOrigin

    public init(
        serial: UInt32,
        address: Data,
        version: UInt8,
        keyless: Bool,
        credentialCodes: [UInt8],
        origin: SessionOrigin
    ) {
        self.serial = serial
        self.address = address
        self.version = version
        self.keyless = keyless
        self.credentialCodes = credentialCodes
        self.origin = origin
    }

    /// `EC:2A:F0:01:02:03`, for a label next to the serial.
    public var addressText: String {
        address.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// What the user must be told about this import, or nil when there is
    /// nothing to say.
    public var exposure: SessionExposure? {
        origin == .deeplink ? .travelledThroughTheSystem : nil
    }
}

/// Why an import was refused, in terms a user interface can show.
///
/// No case carries any part of the blob, and none carries an underlying
/// error: a keychain or file error is a string this code did not write, and
/// the one thing that must never be rendered is nearby. They are the two
/// coarse cases below instead, which is enough to tell a user what to do.
public enum SessionImportError: Error, Hashable, Sendable, CustomStringConvertible {
    /// Not a session at all: the file or link holds something else.
    case notASession
    /// It is a session, cut short.
    case truncated
    /// The checksum does not match. Corrupt in transit, or edited.
    case corrupt
    /// A session format this build does not read.
    case unsupportedVersion(UInt8)
    /// Well formed enough to parse, with a field out of range.
    case malformed
    /// No driver in this build can read this kind of session.
    case unknownDriver(String)
    /// A pairing for a different pump than the one the user selected.
    case wrongPump(expected: String, found: String)
    /// The host could not wrap the session for storage.
    case couldNotWrap
    /// The store refused the write, or could not confirm it.
    case couldNotStore
    /// It was written, and the engine still did not come up paired. The slot
    /// has been erased again.
    case engineDidNotPair(EngineState)
    /// The engine could not be created or could not be driven, so the import
    /// was never confirmed. The slot has been erased again.
    case couldNotConfirm
    /// A one-shot source was used twice.
    case alreadyImported

    public var description: String {
        switch self {
        case .notASession:
            return "this is not a pump pairing"
        case .truncated:
            return "this pairing is incomplete"
        case .corrupt:
            return "this pairing is damaged and cannot be trusted"
        case let .unsupportedVersion(version):
            return "this pairing is version \(version), which this app cannot read"
        case .malformed:
            return "this pairing is not well formed"
        case let .unknownDriver(id):
            return "no driver in this build can read a \(id) pairing"
        case let .wrongPump(expected, found):
            return "this pairing is for pump \(found), not \(expected)"
        case .couldNotWrap:
            return "this device's keystore would not protect the pairing"
        case .couldNotStore:
            return "the pairing could not be saved"
        case let .engineDidNotPair(state):
            return "the pairing was saved and the pump driver still reported \(state); it has been removed again"
        case .couldNotConfirm:
            return "the pairing could not be checked against the pump driver; it has been removed again"
        case .alreadyImported:
            return "this pairing link has already been used; ask for a new one"
        }
    }
}

/// The driver's own parser over a session blob.
///
/// A host must not grow a second parser for a secret format — the two drift,
/// and the one that drifts is the one holding a key. The conformer in
/// `YpsoKit` is three lines over the generated `ypsoInspectSession`, which is
/// the same code path the engine loads through.
public protocol SessionBlobValidator: Sendable {
    /// What this blob identifies, or a reason it is refused. Pure: it stores
    /// nothing and sends nothing.
    func inspect(_ blob: SecretBytes) throws -> SessionSummary
}

/// Validates a session produced elsewhere, writes it, and confirms the engine
/// comes up paired on it.
///
/// Surface-independent: a deeplink, a document picker and a paste all end up
/// here, and the only difference between them is the `SessionOrigin` they
/// pass. See `SessionTransfer.swift` for the first two.
public struct SessionImport: Sendable {
    /// A fresh engine for the device this session is for. It is called after
    /// the write, and the engine it returns must be one that has not loaded
    /// yet — the confirmation is "does a new engine find this and pair".
    public typealias EngineFactory = @Sendable () throws -> any PumpEngine

    public let driverInfo: DriverInfo
    private let services: HostServices
    private let validator: any SessionBlobValidator
    private let resendable: Set<Uuid>
    private let makeEngine: EngineFactory

    public init(
        driverInfo: DriverInfo,
        services: HostServices,
        validator: any SessionBlobValidator,
        resendable: Set<Uuid> = [],
        makeEngine: @escaping EngineFactory
    ) {
        self.driverInfo = driverInfo
        self.services = services
        self.validator = validator
        self.resendable = resendable
        self.makeEngine = makeEngine
    }

    // MARK: - Validation

    /// Check a candidate and say what it is, writing nothing.
    ///
    /// This is the whole of the decision: `import` calls it first and stops
    /// here on any refusal, so nothing reaches the store that did not pass.
    public func inspect(
        _ blob: SecretBytes,
        expecting identity: PumpIdentity? = nil,
        origin: SessionOrigin = .inApp
    ) throws -> ImportedSession {
        let summary: SessionSummary
        do {
            summary = try validator.inspect(blob)
        } catch let error as SessionBlobError {
            throw SessionImportError(error)
        } catch {
            // An unexpected error from a validator is still a refusal. Fail
            // closed: importing a session grants command of an insulin pump.
            throw SessionImportError.malformed
        }

        guard summary.address.count == 6 else { throw SessionImportError.malformed }

        let imported = ImportedSession(
            serial: summary.serial,
            address: summary.address,
            version: summary.version,
            keyless: summary.keyless,
            credentialCodes: Array(summary.credentialCodes),
            origin: origin
        )

        if let expected = identity?.serial, expected != summary.serial {
            throw SessionImportError.wrongPump(
                expected: String(expected),
                found: String(summary.serial)
            )
        }
        if let expected = identity?.address, expected != summary.address {
            throw SessionImportError.wrongPump(
                expected: expected.map { String(format: "%02X", $0) }.joined(separator: ":"),
                found: imported.addressText
            )
        }
        return imported
    }

    // MARK: - Importing

    /// Validate, store, and confirm a fresh engine reaches `.paired`.
    ///
    /// The write is one slot: `Slot.session`, wrapped by the host's own
    /// keystore and filed under the class the driver declared for it. The
    /// monotonic slots are deliberately left alone — `.counters` and
    /// `.nonceState` are what keep a nonce from being reused under a key that
    /// is still live, and the driver already ignores a record that belongs to
    /// a different key. Erasing them here to "start clean" would be the one
    /// way this operation could cause a nonce reuse.
    ///
    /// On any failure after the write, the slot is erased again: a session
    /// that did not bring an engine up is not one to leave lying in the
    /// keychain.
    @discardableResult
    public func `import`(
        _ blob: SecretBytes,
        expecting identity: PumpIdentity? = nil,
        origin: SessionOrigin = .inApp
    ) async throws -> ImportedSession {
        let imported = try inspect(blob, expecting: identity, origin: origin)

        let wrapped: Data
        do {
            wrapped = try await services.crypto.wrap(blob)
        } catch {
            throw SessionImportError.couldNotWrap
        }

        let klass = driverInfo.declaredClass(of: .session) ?? .secret
        do {
            try await services.store.store(wrapped, slot: .session, class: klass)
        } catch {
            throw SessionImportError.couldNotStore
        }

        let state: EngineState
        do {
            state = try await confirm()
        } catch {
            try? await services.store.erase(slot: .session)
            throw SessionImportError.couldNotConfirm
        }
        guard state == .paired else {
            try? await services.store.erase(slot: .session)
            throw SessionImportError.engineDidNotPair(state)
        }
        return imported
    }

    /// Drive a fresh engine over the services this import just wrote to, and
    /// report where it settles. No radio is involved: loading a session is
    /// three loads and an unwrap.
    private func confirm() async throws -> EngineState {
        let host = PumpHost(
            driverInfo: driverInfo,
            engine: try makeEngine(),
            services: services,
            resendable: resendable
        )
        try await host.run()
        return await host.engineState
    }
}

extension SessionImportError {
    /// The driver's refusal, in the host's words. One arm per generated
    /// variant, and an unknown one is still a refusal.
    init(_ error: SessionBlobError) {
        switch error {
        case .NotASession: self = .notASession
        case .Truncated: self = .truncated
        case .BadChecksum: self = .corrupt
        case let .UnsupportedVersion(version): self = .unsupportedVersion(version)
        case .MalformedCredentials, .MalformedBody: self = .malformed
        case let .UnknownDriver(driverId): self = .unknownDriver(driverId)
        }
    }
}

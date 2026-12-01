import Foundation

// Importing a pairing produced somewhere else.

/// Which pump the user said they were importing, to check the blob against.
public struct PumpIdentity: Sendable, Hashable {
    public var serial: UInt32?
    public var address: Data?

    public init(serial: UInt32? = nil, address: Data? = nil) {
        self.serial = serial
        self.address = address
    }
}

public enum SessionOrigin: Sendable, Hashable {
    case inApp
    case deeplink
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

public struct ImportedSession: Sendable, Hashable {
    public let serial: UInt32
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
public enum SessionImportError: Error, Hashable, Sendable, CustomStringConvertible {
    case notASession
    case truncated
    case corrupt
    case unsupportedVersion(UInt8)
    /// Well formed enough to parse, with a field out of range.
    case malformed
    case unknownDriver(String)
    case wrongPump(expected: String, found: String)
    case couldNotWrap
    case couldNotStore
    case engineDidNotPair(EngineState)
    /// The engine could not be created or could not be driven, so the import
    /// was never confirmed.
    case couldNotConfirm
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

public protocol SessionBlobValidator: Sendable {
    func inspect(_ blob: SecretBytes) throws -> SessionSummary
}

/// Validates a session produced elsewhere, writes it, and confirms the engine
/// comes up paired on it.
public struct SessionImport: Sendable {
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
            // An unexpected error from a validator is still a refusal.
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
    /// report where it settles.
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
    /// The driver's refusal, in the host's words.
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

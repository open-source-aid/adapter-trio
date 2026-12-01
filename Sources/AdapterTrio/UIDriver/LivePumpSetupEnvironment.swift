import Foundation

/// The `PumpSetupEnvironment` that ships: CoreBluetooth, the keychain, and
/// `PumpHostKit`'s own intakes.
public final class LivePumpSetupEnvironment: PumpSetupEnvironment, @unchecked Sendable {
    public let driverInfo: DriverInfo?

    private let transport: CoreBluetoothTransport
    private let sessionLinks: SessionLinkIntake
    private let sessionFiles: SessionFileIntake
    private let serverKeys: PendoraLinkIntake
    private let protection: HostKeyProtection
    /// The keystore, for the one question that must be answered without
    /// writing to it: is a server key already filed for this pump?
    private let crypto: CryptoKitCryptoProvider?
    /// The app's held link, asked for rather than pushed.
    private let waitingLinks: (@Sendable () -> URL?)?

    private let lock = NSLock()
    /// The pump the user chose, so that bonding knows what to connect to.
    private var selected: DiscoveredPump?

    /// - Parameters: - transport: the same transport the host will go on to
    /// use, so that an address found while scanning is one a connect can use.
    /// - format: the app's `trio://pump-session` decoder. See above. - once:
    /// shared with every other link path in the app.
    public init(
        driverInfo: DriverInfo,
        transport: CoreBluetoothTransport,
        sessionImport: SessionImport,
        serverKeyImport: ServerKeyImport,
        format: any SessionTransferFormat,
        protection: HostKeyProtection,
        once: OneShotLinks,
        crypto: CryptoKitCryptoProvider? = nil,
        waitingLinks: (@Sendable () -> URL?)? = nil
    ) {
        self.waitingLinks = waitingLinks
        self.driverInfo = driverInfo
        self.transport = transport
        self.protection = protection
        self.crypto = crypto
        sessionLinks = SessionLinkIntake(format: format, importer: sessionImport, once: once)
        sessionFiles = SessionFileIntake(format: format, importer: sessionImport)
        serverKeys = PendoraLinkIntake(importer: serverKeyImport, once: once)
    }

    // MARK: - Scanning

    /// Advertisements a linked driver claimed, and nothing else.
    public func discoveredPumps() -> AsyncStream<DiscoveredPump> {
        let advertisements = transport.scan(matching: nil)
        let driverId = driverInfo?.id
        return AsyncStream { continuation in
            let task = Task {
                for await advertisement in advertisements {
                    guard let claimed = DiscoveredPumpFilter.claimed(advertisement, driverId: driverId) else {
                        continue
                    }
                    continuation.yield(claimed)
                }
                continuation.finish()
            }
            continuation.onTermination = { [transport] _ in
                task.cancel()
                transport.stopScan()
            }
        }
    }

    public func stopDiscovery() async {
        transport.stopScan()
    }

    public func select(_ pump: DiscoveredPump) async throws {
        guard let driverInfo else { throw TrioPumpAdapterError.driverNotLinked }
        guard pump.match.driverId == driverInfo.id else { throw TrioPumpAdapterError.driverNotLinked }
        lock.withLock { selected = pump }
    }

    // MARK: - Bonding

    public var bondingState: BondingState {
        get async { transport.bondingState }
    }

    public func bondingStates() -> AsyncStream<BondingState> {
        transport.bondingStates
    }

    /// Connect, and read an attribute the pump protects.
    public func beginBonding() async {
        let pump = lock.withLock { selected }
        guard let address = pump?.advertisement.address, let characteristic = driverInfo?.gatt.first else { return }
        guard case .done = await transport.perform(.connect(address: address)) else { return }
        _ = await transport.perform(
            .read(service: characteristic.service, characteristic: characteristic.characteristic)
        )
    }

    // MARK: - A link the app is holding

    public func claimWaitingLink() async -> URL? { waitingLinks?() }

    // MARK: - Importing

    /// - Throws: `SessionImportError`, unwrapped. The intakes throw it and
    /// this adds nothing: the screen shows that error's own sentence and
    /// nothing else.
    public func importSession(from source: SessionImportSource) async throws -> ImportedSession {
        switch source {
        case let .link(url):
            return try await sessionLinks.accept(url, expecting: expectedIdentity())
        case let .file(url):
            return try await sessionFiles.accept(contents: try contents(of: url), expecting: expectedIdentity())
        }
    }

    /// - Throws: `ServerKeyImportError`, unwrapped, for the same reason.
    public func inspectServerKeyLink(_ link: URL) async throws -> ImportedServerKey {
        try await serverKeys.inspect(link: link)
    }

    public func importServerKey(from link: URL) async throws -> ImportedServerKey {
        try await serverKeys.import(link: link)
    }

    public var keyProtection: HostKeyProtection {
        get async { protection }
    }

    // MARK: - Pairing preconditions

    /// `CryptoKitCryptoProvider.hasKey(for:)` — the keystore's own existence
    /// check, which reads nothing and creates nothing. With no provider in
    /// hand the answer is `.cannotTell`, which refuses pairing rather than
    /// risking an agreement key minted on the spot.
    public func serverKeyPresence(forSerial serial: String) async -> ServerKeyPresence {
        guard let crypto else { return .cannotTell }
        return crypto.hasKey(for: ServerKeyImport.keyRef(forSerial: serial)) ? .present : .absent
    }

    // MARK: - Reading a picked file

    /// The bytes of a file the document picker returned.
    private func contents(of url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { throw SessionImportError.notASession }
        return data
    }

    /// The pump the user picked, so an import for a different one is refused
    /// as `wrongPump` rather than silently replacing the pairing.
    private func expectedIdentity() -> PumpIdentity? {
        guard let selected = lock.withLock({ selected }) else { return nil }
        return PumpIdentity(serial: nil, address: selected.advertisement.address)
    }
}

/// What the seam answers before an app has wired any of it up.
public final class UnconfiguredSetupEnvironment: PumpSetupEnvironment, Sendable {
    public init() {}

    /// Nil, and it means it: nothing in this build has been given a driver, a
    /// radio or a transfer format.
    public let driverInfo: DriverInfo? = nil

    public func discoveredPumps() -> AsyncStream<DiscoveredPump> {
        AsyncStream { $0.finish() }
    }

    public func stopDiscovery() async {}

    public func select(_: DiscoveredPump) async throws {
        throw TrioPumpAdapterError.driverNotLinked
    }

    public var bondingState: BondingState { get async { .unknown } }

    public func bondingStates() -> AsyncStream<BondingState> {
        AsyncStream { $0.finish() }
    }

    public func beginBonding() async {}

    /// `unknownDriver`, because that is what is true: with no transfer format
    /// and no driver wired in, nothing in this build can read a pairing.
    public func importSession(from _: SessionImportSource) async throws -> ImportedSession {
        throw SessionImportError.unknownDriver(TrioPumpManager.selection.id)
    }

    public func inspectServerKeyLink(_: URL) async throws -> ImportedServerKey {
        throw ServerKeyImportError.couldNotBeRead
    }

    public func importServerKey(from _: URL) async throws -> ImportedServerKey {
        throw ServerKeyImportError.couldNotBeRead
    }

    /// Nothing is stored, so nothing is protected.
    public var keyProtection: HostKeyProtection { get async { .memoryOnly } }

    /// There is no keystore to ask, so the answer is "cannot tell" and not
    /// "no" — and either way pairing is refused.
    public func serverKeyPresence(forSerial _: String) async -> ServerKeyPresence { .cannotTell }
}

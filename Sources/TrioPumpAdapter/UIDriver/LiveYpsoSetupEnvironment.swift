import Foundation
import PumpHostKit
import YpsoKitUI
import YpsoKit

/// The `PumpSetupEnvironment` that ships: CoreBluetooth, the keychain, and
/// `PumpHostKit`'s own intakes.
///
/// Nothing here is exercised by a test — it needs a radio, a keychain and a
/// link someone else produced — and that is stated rather than implied. What
/// *is* tested is everything it delegates to: `DiscoveredPumpFilter`, and
/// `TrioPumpManager`'s forwarding of every seam member.
///
/// ## One transfer format, supplied from outside
///
/// A link parser belongs in the driver, not in a host — `PumpHostKit` says so
/// where `SessionTransferFormat` is declared, and this package does not grow a
/// second decoder for a secret format. The format is therefore a constructor
/// parameter, and the app passes the one it owns. `OneShotLinks` is a
/// parameter for the same reason: there must be exactly one behind every path
/// a link can arrive on, or a link burned on one still looks fresh on another.
public final class LiveYpsoSetupEnvironment: PumpSetupEnvironment, @unchecked Sendable {
    public let driverInfo: DriverInfo?

    private let transport: CoreBluetoothTransport
    private let sessionLinks: SessionLinkIntake
    private let sessionFiles: SessionFileIntake
    private let serverKeys: PendoraLinkIntake
    private let protection: HostKeyProtection
    /// The keystore, for the one question that must be answered without
    /// writing to it: is a server key already filed for this pump?
    ///
    /// Optional because an app that never pairs does not need to supply it,
    /// and because adding it was not allowed to break a call site. Nil is not
    /// "no key": it is `.cannotTell`, which refuses pairing. An app that wants
    /// the pairing branch passes the same `CryptoKitCryptoProvider` it built
    /// `serverKeyImport` and `protection` from.
    private let crypto: CryptoKitCryptoProvider?
    /// The app's held link, asked for rather than pushed.
    ///
    /// A pairing link can arrive long before any of these screens exist — it
    /// is what opened the app — and `onOpenURL` only reaches a view that is
    /// already showing. The app holds it unrendered and answers this once;
    /// nothing is decoded, stored or logged on the way through, and the link
    /// is burned by the same `OneShotLinks` these intakes were built with.
    private let waitingLinks: (@Sendable () -> URL?)?

    private let lock = NSLock()
    /// The pump the user chose, so that bonding knows what to connect to.
    private var selected: DiscoveredPump?

    /// - Parameters:
    ///   - transport: the same transport the host will go on to use, so that
    ///     an address found while scanning is one a connect can use.
    ///   - format: the app's `trio://pump-session` decoder. See above.
    ///   - once: shared with every other link path in the app.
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
    ///
    /// The scan itself is unfiltered — `BleMatch.serviceUuids` is empty for
    /// this pump, so there is nothing to hand CoreBluetooth — and every
    /// advertisement is then put to `matchAdvertisement`. An advertisement no
    /// driver claims never reaches the stream, which is the seam's rule.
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
    ///
    /// There is no `pair` on `CBCentralManager`: bonding starts when an
    /// operation hits an attribute that demands encryption. The attribute is
    /// the driver's first declared characteristic — the driver declares what
    /// it talks to, and this package does not keep a second list of UUIDs.
    /// The read's own result is discarded: what happens to the bond is
    /// reported on `bondingStates()`, which is the only thing iOS lets an app
    /// see of it.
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
    ///   this adds nothing: the screen shows that error's own sentence and
    ///   nothing else.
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
    ///
    /// Security-scoped access is opened and closed here because the picker's
    /// URL is only readable between the two. A file that cannot be read is
    /// `notASession`: no other case is true, and the error's own sentence is
    /// the whole of what the screen may show — a file-system error is a string
    /// this code did not write, with the thing that must never be rendered
    /// nearby.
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
///
/// Every member refuses, and refuses with something true: `driverInfo` is nil,
/// which is the seam's spelling of "this build cannot talk to this pump", and
/// the scan screen says exactly that instead of showing an empty list. Nothing
/// here pretends to scan, and nothing here pretends to import.
public final class UnconfiguredSetupEnvironment: PumpSetupEnvironment, Sendable {
    public init() {}

    /// Nil, and it means it: nothing in this build has been given a driver,
    /// a radio or a transfer format.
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
        throw SessionImportError.unknownDriver(YpsoDriver.id)
    }

    public func inspectServerKeyLink(_: URL) async throws -> ImportedServerKey {
        throw ServerKeyImportError.couldNotBeRead
    }

    public func importServerKey(from _: URL) async throws -> ImportedServerKey {
        throw ServerKeyImportError.couldNotBeRead
    }

    /// Nothing is stored, so nothing is protected. `.memoryOnly` is the one
    /// case that does not overstate that.
    public var keyProtection: HostKeyProtection { get async { .memoryOnly } }

    /// There is no keystore to ask, so the answer is "cannot tell" and not
    /// "no" — and either way pairing is refused.
    public func serverKeyPresence(forSerial _: String) async -> ServerKeyPresence { .cannotTell }
}

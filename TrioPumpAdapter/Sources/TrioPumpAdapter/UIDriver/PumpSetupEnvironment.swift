import Foundation
import PumpHostKit
import YpsoKitUI

// The half of `YpsoPumpUIDriver` that is not the engine.
//
// `YpsoPumpUIDriver` asks for two unrelated things. `snapshot()`,
// `snapshotUpdates()` and `unpair()` are about the pump this manager is
// driving, and they are answered from `PumpHostSession` — the one path to the
// engine, and the only one there will ever be. Everything else — scanning,
// bonding, importing a pairing, importing a server key — happens *before*
// there is anything to drive and touches the radio and the keystore directly.
//
// This protocol is that second half, named so it can be replaced in a test.
// `LiveYpsoSetupEnvironment` is the one that ships; `TrioPumpManager` forwards
// its seam members to whichever it was given and adds nothing of its own
// except remembering what was selected.

/// Everything the setup screens need that is not the engine.
///
/// Member for member, this is `YpsoPumpUIDriver` minus `snapshot()`,
/// `snapshotUpdates()` and `unpair()`. The contract is the seam's, including
/// the two that matter most:
///
/// * `discoveredPumps()` yields only advertisements a linked driver *claimed*.
///   The filtering is `matchAdvertisement`'s, and it happens here, because the
///   UI does none.
/// * `importSession` and `importServerKey` throw `SessionImportError` and
///   `ServerKeyImportError` **unwrapped**. The screens render those errors'
///   own descriptions and nothing else, and those descriptions are uniform on
///   purpose — see `YpsoKitUI`'s `RefusalText`.
public protocol PumpSetupEnvironment: AnyObject, Sendable {
    /// What the linked driver declares, or nil when this build has none.
    var driverInfo: DriverInfo? { get }

    func discoveredPumps() -> AsyncStream<DiscoveredPump>
    func stopDiscovery() async
    func select(_ pump: DiscoveredPump) async throws

    var bondingState: BondingState { get async }
    func bondingStates() -> AsyncStream<BondingState>
    func beginBonding() async

    /// A link the app took from the operating system before the setup flow
    /// was on screen, handed over once. See `YpsoPumpUIDriver`, which this is
    /// the other half of; the app supplies it from the one intake that holds
    /// such links, and claiming is destructive.
    func claimWaitingLink() async -> URL?

    func importSession(from source: SessionImportSource) async throws -> ImportedSession
    /// Reads the link and reports the pump it names, filing nothing and spending nothing.
    func inspectServerKeyLink(_ link: URL) async throws -> ImportedServerKey
    func importServerKey(from link: URL) async throws -> ImportedServerKey

    var keyProtection: HostKeyProtection { get async }

    /// Whether a server key is already filed for `serial`, asked **without
    /// creating one**.
    ///
    /// This is the one question in the seam where a wrong answer is
    /// irreversible. `CryptoProvider.keyAgree` and `publicKey(for:)` both
    /// generate an agreement key on first use, so neither can be used to look:
    /// asking them about a key that is not there files a fresh random one, and
    /// a pairing run against it keys the pump to a secret nobody holds. That
    /// is a pump no app can talk to again.
    ///
    /// So the question is asked of the keystore's own existence check, and an
    /// environment that cannot reach one answers `.cannotTell` rather than
    /// guessing. `.cannotTell` blocks pairing; see `YpsoPairingReadiness`.
    func serverKeyPresence(forSerial serial: String) async -> ServerKeyPresence
}

public extension PumpSetupEnvironment {
    /// Nothing waiting. An environment the app has not wired to a link intake
    /// holds no link, and says so.
    func claimWaitingLink() async -> URL? { nil }

    /// Fails closed. An environment that has not been given a keystore cannot
    /// tell, and saying so is the only safe default — see above.
    func serverKeyPresence(forSerial _: String) async -> ServerKeyPresence { .cannotTell }
}

/// `matchAdvertisement`, as the scan screen needs it.
///
/// One place, so that "is this a pump we can talk to" is asked exactly once in
/// this stack and is asked of the registry in the bindings rather than of a
/// name prefix copied into Swift.
public enum DiscoveredPumpFilter {
    /// The advertisement as a `DiscoveredPump`, or nil when no linked driver
    /// claimed it.
    ///
    /// - Parameter driverId: when given, only that driver's claims are kept,
    ///   so a build with several pump drivers linked does not offer a Medtrum
    ///   patch on the YpsoPump setup screen.
    public static func claimed(_ advertisement: Advertisement, driverId: String? = nil) -> DiscoveredPump? {
        let matches = matchAdvertisement(advertisement: advertisement)
        guard let match = driverId.map({ id in matches.first { $0.driverId == id } }) ?? matches.first else {
            return nil
        }
        return DiscoveredPump(advertisement: advertisement, match: match)
    }
}

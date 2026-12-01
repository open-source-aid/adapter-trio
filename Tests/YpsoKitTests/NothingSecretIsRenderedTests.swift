import AdapterTrio
import XCTest
@testable import YpsoKit

/// The rule this package is held to from the outside: nothing it renders may
/// carry a session blob, a link, a password or key bytes — not in a label,
/// not in a debug string, not in a preview fixture.
///
/// The test works by handing the view models links whose parameters are a
/// known fixture, driving every state they have, and then searching
/// everything they expose — including `String(describing:)` of the whole
/// stage, which catches anything stashed in an associated value — for any
/// trace of them.
@MainActor final class NothingSecretIsRenderedTests: XCTestCase {
    /// Stands in for a 32-byte session key. Not a real one, and not reachable
    /// through the seam: the point is that it must not come out the other end
    /// even when it is fed in.
    private static let fixtureKeyBytes = Data((0 ..< 32).map { UInt8(0xA0 &+ $0) })
    private static var fixtureKeyHex: String {
        fixtureKeyBytes.map { String(format: "%02x", $0) }.joined()
    }

    private static var fixtureKeyBase64: String {
        fixtureKeyBytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static var sessionLink: URL {
        URL(string: "trio://pump-session?v=1&d=\(fixtureKeyBase64)")!
    }

    private static var pendoraLink: URL {
        URL(string: "pendora://session?d=\(fixtureKeyBase64)&k=\(fixtureKeyHex)")!
    }

    private func assertNothingLeaked(_ strings: [String], file: StaticString = #filePath, line: UInt = #line) {
        let forbidden = [
            Self.fixtureKeyHex,
            Self.fixtureKeyBase64,
            Self.sessionLink.absoluteString,
            Self.pendoraLink.absoluteString,
            "trio://",
            "pendora://"
        ]
        for rendered in strings {
            for secret in forbidden {
                XCTAssertFalse(
                    rendered.contains(secret),
                    "a rendered string carried \(secret.prefix(12))…",
                    file: file,
                    line: line
                )
            }
        }
    }

    func testTheSessionImportScreenNeverEchoesTheLinkItWasGiven() async {
        for result in [
            Result<ImportedSession, any Error>.success(PreviewYpsoPump.sessionFixture),
            .failure(SessionImportError.corrupt),
            .failure(SessionImportError.alreadyImported)
        ] {
            let model = YpsoSessionImportViewModel(
                pump: PreviewYpsoPump(sessionResult: result),
                onImported: { _ in }
            )
            model.accept(link: Self.sessionLink)
            await model.importTask?.value

            assertNothingLeaked([
                String(describing: model.stage),
                model.refusal ?? "",
                model.exposureWarning ?? "",
                model.imported.map { String(describing: $0) } ?? ""
            ])
        }
    }

    func testTheHandoverDrawerNeverEchoesTheLinkOrThePassword() async {
        for result in [
            Result<ImportedServerKey, any Error>.success(PreviewYpsoPump.serverKeyFixture),
            .failure(ServerKeyImportError.couldNotBeRead),
            .failure(ServerKeyImportError.noKeyForThisPump)
        ] {
            let model = PendoraHandoverViewModel(pump: PreviewYpsoPump(serverKeyResult: result))
            model.accept(link: Self.pendoraLink)
            await model.task?.value

            assertNothingLeaked([String(describing: model.prompt), String(describing: model.status)])

            model.confirm()
            await model.task?.value

            assertNothingLeaked([
                String(describing: model.prompt),
                String(describing: model.status)
            ])
        }
    }

    func testTheSettingsScreenRendersNothingSecret() async {
        for snapshot in [
            PreviewYpsoPump.pairedSnapshot,
            PreviewYpsoPump.unpairedSnapshot,
            PreviewYpsoPump.alarmingSnapshot
        ] {
            let model = YpsoSettingsViewModel(pump: PreviewYpsoPump(snapshots: [snapshot]))
            model.start()
            await model.watchTask?.value

            assertNothingLeaked([
                String(describing: model.snapshot),
                model.serialText,
                model.modeText,
                model.basalText,
                model.bolusText,
                model.extendedBolusText,
                model.reservoirText,
                model.batteryText,
                model.lastCommunicationText,
                model.engineStateText,
                model.unpairedStatement
            ] + model.alarms)
        }
    }

    /// The fixtures themselves. A preview is checked into git, so a secret in
    /// one is a secret in git.
    func testNoFixtureCarriesKeyMaterial() {
        assertNothingLeaked([
            String(describing: PreviewYpsoPump.sessionFixture),
            String(describing: PreviewYpsoPump.sessionFromFileFixture),
            String(describing: PreviewYpsoPump.serverKeyFixture),
            String(describing: PreviewYpsoPump.pairedSnapshot),
            String(describing: PreviewYpsoPump.alarmingSnapshot),
            String(describing: PreviewYpsoPump.driverInfoFixture)
        ] + PreviewYpsoPump.discoveredFixtures.map { String(describing: $0) })
    }
}

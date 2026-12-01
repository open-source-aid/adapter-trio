import Foundation
import AdapterTrio
import SwiftUI

/// What a Pendora hand-over link means for this phone.
public enum PendoraKind: Equatable, Sendable {
    /// No pump set up yet.
    case add
    /// A different pump is set up; switch to this one.
    case replace
    /// This pump is set up and a key is already filed for it.
    case alreadyAdded
    /// This pump is set up but has no usable key yet.
    case update
}

/// A hand-over link that has arrived and is proposing to pair the pump it carries.
/// Nothing is consumed until the person confirms.
public struct PendoraDecision: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let serial: String
    public let kind: PendoraKind
    /// The pump this phone is already set up for, when there is one.
    public let currentSerial: String?

    public init(serial: String, kind: PendoraKind, currentSerial: String? = nil) {
        self.serial = serial
        self.kind = kind
        self.currentSerial = currentSerial
    }

    public static func == (a: PendoraDecision, b: PendoraDecision) -> Bool {
        a.id == b.id
    }

    public var isReplace: Bool { kind == .replace }
    /// `alreadyAdded` is a message, not a question.
    public var showsConfirm: Bool { kind != .alreadyAdded }

    public var title: String {
        switch kind {
        case .add: return String(localized: "Add this pump?", bundle: .module, comment: "Hand-over drawer title")
        case .replace: return String(localized: "Replace your pump?", bundle: .module, comment: "Hand-over drawer title")
        case .alreadyAdded: return String(localized: "Already set up", bundle: .module, comment: "Hand-over drawer title")
        case .update: return String(localized: "Update this pump?", bundle: .module, comment: "Hand-over drawer title")
        }
    }

    public var body: String {
        switch kind {
        case .add: return String(localized: "Set this phone up to run and secure this pump", bundle: .module, comment: "Hand-over drawer body")
        case .replace: return String(localized: "Switch this phone over to this pump", bundle: .module, comment: "Hand-over drawer body")
        case .alreadyAdded: return String(localized: "This phone is already set up for this pump", bundle: .module, comment: "Hand-over drawer body")
        case .update: return String(localized: "Refresh this pump's security on this phone", bundle: .module, comment: "Hand-over drawer body")
        }
    }

    public var confirmButton: String {
        switch kind {
        case .add: return String(localized: "Add this pump", bundle: .module, comment: "Hand-over drawer button")
        case .replace: return String(localized: "Replace the pump", bundle: .module, comment: "Hand-over drawer button")
        case .alreadyAdded: return ""
        case .update: return String(localized: "Update", bundle: .module, comment: "Hand-over drawer button")
        }
    }
}

/// Where the offline key exchange stands.
public enum PendoraHandoverStatus: Equatable, Sendable {
    case idle
    case working
    case done
    /// `canRetry` is false whenever a second attempt could re-key a pump that
    /// already took a key, and whenever the link is spent.
    case failed(String, canRetry: Bool)
}

/// What the drawer shows: a proposal, or a link that could not be read.
public enum PendoraPrompt: Identifiable, Equatable, Sendable {
    case confirm(PendoraDecision)
    case refused(String)

    public var id: String {
        switch self {
        case let .confirm(decision): return decision.id.uuidString
        case let .refused(message): return "refused:\(message)"
        }
    }

    public var serial: String? {
        if case let .confirm(decision) = self { return decision.serial }
        return nil
    }
}

/// The hand-over drawer's state: inspect the link, propose, then file the key and pair.
@MainActor public final class PendoraHandoverViewModel: ObservableObject {
    @Published public private(set) var prompt: PendoraPrompt?
    @Published public private(set) var status: PendoraHandoverStatus = .idle

    private let pump: any YpsoPumpUIDriver
    private let onPaired: @MainActor () -> Void
    private var link: URL?
    /// Internal so the tests can await the work in flight.
    private(set) var task: Task<Void, Never>?

    public init(pump: any YpsoPumpUIDriver, onPaired: @escaping @MainActor () -> Void = {}) {
        self.pump = pump
        self.onPaired = onPaired
    }

    /// True while the drawer is in its setting-up phase.
    public var settingUp: Bool { status != .idle }
    /// Locked only while the exchange is in flight.
    public var locked: Bool { status == .working }

    /// A `pendora://session` link the operating system handed over. The link is held,
    /// not spent: it is inspected so the drawer can name the pump first.
    public func accept(link url: URL) {
        guard task == nil || status == .idle else { return }
        link = url
        status = .idle
        task = Task { [pump] in
            defer { self.task = nil }
            do {
                let key = try await pump.inspectServerKeyLink(url)
                let snapshot = await pump.snapshot()
                let current = snapshot.serial.map(String.init)
                self.prompt = .confirm(
                    PendoraDecision(serial: key.serial, kind: await self.kind(for: key.serial, current: current, snapshot: snapshot), currentSerial: current)
                )
            } catch {
                self.link = nil
                self.prompt = .refused(refusalText(for: error))
            }
        }
    }

    private func kind(for serial: String, current: String?, snapshot: YpsoPumpSnapshot) async -> PendoraKind {
        guard let current, !current.isEmpty else { return .add }
        guard current == serial else { return .replace }
        let readiness = await pump.pairingReadiness()
        return snapshot.isPaired && readiness.serverKey == .present ? .alreadyAdded : .update
    }

    /// File the key the link carries and pair the pump. The link is spent here.
    public func confirm() {
        guard let url = link, status == .idle else { return }
        link = nil
        status = .working
        task = Task { [pump] in
            defer { self.task = nil }
            do {
                let imported = try await pump.importServerKey(from: url)
                // The bundle names the pump, so nothing is scanned for.
                guard let address = imported.address else {
                    self.status = .failed(
                        String(
                            localized: "This transfer does not name the pump's Bluetooth address.",
                            bundle: .module,
                            comment: "Pairing blocker"
                        ),
                        canRetry: false
                    )
                    return
                }
                try await pump.adopt(address: address, serial: imported.serial)
            } catch {
                // The link is one-shot whatever happened to it: no retry.
                self.status = .failed(refusalText(for: error), canRetry: false)
                return
            }
            await self.pair()
        }
    }

    /// Try the exchange again. The key is already filed, so only the pairing runs.
    public func retry() {
        guard case .failed(_, true) = status else { return }
        status = .working
        task = Task {
            defer { self.task = nil }
            await self.pair()
        }
    }

    private func pair() async {
        switch await pump.pairPump() {
        case .paired:
            status = .done
            onPaired()
        case let .notAttempted(blocker):
            status = .failed(text(for: blocker), canRetry: false)
        case let .refused(reason):
            status = .failed(text(for: reason), canRetry: true)
        case let .failed(reason):
            // The trace says where it stopped, which the reason alone does not.
            let trace = (await pump.lastPairingTrace()).suffix(10).joined(separator: "\n")
            let detail = trace.isEmpty ? "" : "\n\n" + trace
            status = .failed(text(for: reason) + detail, canRetry: true)
        case .unresolved:
            // The pump may already hold the new key: never offer a one-tap retry.
            status = .failed(
                String(
                    localized: "No answer came back, and the pump may already hold the new key. Reconnect to the pump to see where it stands.",
                    bundle: .module,
                    comment: "Pairing outcome unknown"
                ),
                canRetry: false
            )
        }
    }

    /// Close the drawer. Refused while the exchange is in flight.
    public func cancel() {
        guard !locked else { return }
        link = nil
        prompt = nil
        status = .idle
    }

    private func text(for reason: Refusal) -> String {
        switch reason {
        case .notPaired:
            return String(localized: "The pump would not start a key exchange. Wake its screen and keep it close.", bundle: .module, comment: "Pairing refusal")
        case .unsupported:
            return String(localized: "This pump has no key exchange to run.", bundle: .module, comment: "Pairing refusal")
        case .busy:
            return String(localized: "The pump is busy. Wait for it to finish and try again.", bundle: .module, comment: "Pairing refusal")
        case .notBuilt:
            return String(localized: "This build of Trio cannot pair a pump.", bundle: .module, comment: "Pairing refusal")
        default:
            return String(localized: "The pump would not take the key.", bundle: .module, comment: "Pairing refusal")
        }
    }

    private func text(for reason: Failure) -> String {
        switch reason {
        case .keyRejected:
            return String(localized: "The pump rejected this key. It is not the one it was provisioned with.", bundle: .module, comment: "Pairing failure")
        case let .status(code):
            return String(
                format: String(localized: "The pump answered with error %@.", bundle: .module, comment: "Pairing failure, pump status code"),
                String(format: "0x%02X", code)
            )
        case .disconnected:
            return String(localized: "The pump disconnected during the exchange. Keep it close and try again.", bundle: .module, comment: "Pairing failure")
        case .host:
            return String(localized: "This phone could not complete the exchange.", bundle: .module, comment: "Pairing failure")
        default:
            return String(localized: "The exchange did not complete.", bundle: .module, comment: "Pairing failure")
        }
    }

    private func text(for blocker: YpsoPairingBlocker) -> String {
        switch blocker {
        case .noPumpSelected:
            return String(localized: "This phone has not found the pump yet.", bundle: .module, comment: "Pairing blocker")
        case .noPairingRecord:
            return String(localized: "There is no pairing for this pump on this phone yet.", bundle: .module, comment: "Pairing blocker")
        case .noServerKey:
            return String(localized: "No key is filed for this pump.", bundle: .module, comment: "Pairing blocker")
        case .serverKeyUnknown:
            return String(localized: "This phone could not tell whether a key is filed for this pump.", bundle: .module, comment: "Pairing blocker")
        case .bondingFailed:
            return String(localized: "This phone is not paired with the pump in its Bluetooth settings.", bundle: .module, comment: "Pairing blocker")
        }
    }
}

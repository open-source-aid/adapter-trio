import Foundation

#if canImport(CoreBluetooth)
import CoreBluetooth

// MARK: - UUID conversion

public extension CBUUID {
    /// The driver's 128-bit `Uuid` as CoreBluetooth wants it.
    ///
    /// `Uuid` crosses the ABI as sixteen raw bytes with no parser on either
    /// side, so the hyphenated form `CBUUID(string:)` wants is built here.
    /// CoreBluetooth may normalise a Bluetooth-base UUID back down to its
    /// 16- or 32-bit alias; `Uuid(widening:)` expands it again, so the round
    /// trip is lossless.
    convenience init(osaid uuid: Uuid) {
        self.init(string: uuid.uuidString)
    }
}

public extension Uuid {
    /// The Bluetooth SIG base UUID, `00000000-0000-1000-8000-00805F9B34FB`.
    ///
    /// A 16- or 32-bit UUID is this one with the alias written into the first
    /// four bytes.
    static let bluetoothBase = Data([
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00,
        0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB
    ])

    /// Widens a `CBUUID` to the 128-bit form the driver contract uses.
    ///
    /// `CBUUID.data` is 2, 4 or 16 bytes depending on how CoreBluetooth chose
    /// to store it; the short forms are aliases into the Bluetooth base UUID.
    init?(widening uuid: CBUUID) {
        let data = uuid.data
        switch data.count {
        case 16:
            self = data
        case 4:
            var bytes = Uuid.bluetoothBase
            bytes.replaceSubrange(0 ..< 4, with: data)
            self = bytes
        case 2:
            var bytes = Uuid.bluetoothBase
            bytes.replaceSubrange(2 ..< 4, with: data)
            self = bytes
        default:
            return nil
        }
    }
}

// MARK: - Bonding

/// What this transport has been able to learn about bonding with the pump.
///
/// ## What iOS permits
///
/// A central on iOS cannot initiate bonding. There is no `pair`, `bond` or
/// `isPaired` member on `CBCentralManager` or `CBPeripheral` in any SDK this
/// package targets (checked against the iOS 17 through 27 headers), no way to
/// hand CoreBluetooth the passkey, and no callback that announces the system
/// sheet. Pairing starts implicitly: an operation touches an attribute the
/// peripheral protects, the peripheral answers `INSUFFICIENT_AUTHENTICATION`
/// or `INSUFFICIENT_ENCRYPTION`, and the OS puts up its own dialog where the
/// user types the number the pump is showing.
///
/// Everything below is therefore *inferred* from what the link does, and says
/// so: `.unknown` means nothing has demanded encryption yet, not "not bonded".
public enum BondingState: Equatable, Sendable, CustomStringConvertible {
    /// Nothing has asked for an encrypted link yet, so there is nothing to
    /// report. iOS offers no way to ask whether a bond exists, so this is also
    /// where a freshly launched app starts even when the phone is bonded.
    case unknown
    /// An operation hit an attribute that requires encryption, so iOS has
    /// begun pairing and is showing (or is about to show) its passkey dialog.
    /// This is the state a UI turns into "enter the code shown on your pump".
    case pairing
    /// The pump answered an ATT request after a pairing prompt, which it can
    /// only do over an encrypted, bonded link.
    case bonded
    /// Pairing did not complete. The reason is as specific as CoreBluetooth
    /// allows, which is not very.
    case failed(BondingFailure)

    /// True while the user is expected to be looking at the pump's screen.
    public var isPairing: Bool { self == .pairing }

    public var description: String {
        switch self {
        case .unknown: return "bonding: unknown"
        case .pairing: return "bonding: pairing"
        case .bonded: return "bonding: bonded"
        case let .failed(reason): return "bonding: failed (\(reason))"
        }
    }
}

/// Why pairing did not complete, as far as CoreBluetooth says.
public enum BondingFailure: Equatable, Sendable, CustomStringConvertible {
    /// `CBError.encryptionTimedOut`. The three outcomes a user can produce —
    /// dismissing the dialog, typing the wrong number, and letting it stand
    /// until the pump gives up — all arrive here, as a disconnect carrying
    /// this one code. iOS does not distinguish them, so neither does this.
    case notCompleted
    /// `CBError.peerRemovedPairingInformation`. The pump has forgotten the
    /// bond this phone still holds; the phone's side has to be removed in
    /// Settings before pairing can succeed again.
    case peerForgotBond
    /// `CBError.tooManyLEPairedDevices`. The phone cannot store another bond.
    case tooManyPairedDevices
    /// The link went away while the dialog was up, taking the dialog with it.
    case linkLost

    public var description: String {
        switch self {
        case .notCompleted: return "not completed (cancelled, wrong code, or timed out)"
        case .peerForgotBond: return "the pump no longer holds this bond"
        case .tooManyPairedDevices: return "this phone cannot store another bond"
        case .linkLost: return "the link dropped while pairing"
        }
    }
}

// MARK: - Errors surfaced as results

/// What a CoreBluetooth error actually means, before it is flattened into a
/// `BleResult`.
///
/// The split that matters: an ATT status saying the link must be encrypted is
/// not a refusal and not a failure — it is the OS announcing that it is about
/// to ask the user to pair.
enum BleErrorClass: Equatable {
    /// `INSUFFICIENT_AUTHENTICATION` (0x05) or `INSUFFICIENT_ENCRYPTION`
    /// (0x0F). iOS is starting pairing; the operation did not happen.
    case pairingRequired(code: UInt8)
    /// `INSUFFICIENT_AUTHORIZATION` (0x08). Deliberately *not* a pairing
    /// prompt: authorisation is an application-level credential, CoreBluetooth
    /// starts no pairing for it, and the driver treats it as "that credential
    /// was refused, try the next one" rather than as a security-level problem.
    /// Not terminal either — the engine has work to do about it.
    case authorizationRequired(code: UInt8)
    /// Any other ATT status: the pump answered, and said no.
    case pumpRefused(code: UInt8)
    /// The link is not there. Includes the codes CoreBluetooth reports when
    /// pairing itself fails, because those arrive as a disconnect.
    case linkLost(bonding: BondingFailure?)
    /// Nothing better is known.
    case terminal
}

/// How a CoreBluetooth error becomes a `BleResult`.
///
/// This is the only place the mapping lives, so it can be read in one go: an
/// ATT status from the peripheral is `.status` — including the ones that mean
/// "pair first", because the driver contract already gives those three codes
/// their ATT meaning and separates them from the pump's own error range at
/// 0x80 — a link that went away is `.disconnected`, anything else is
/// `.failed`. Nothing here ever retries, and no classification path invents a
/// result that would make the host retry on the transport's behalf.
enum BleErrorMapping {
    static func classify(_ error: Error) -> BleErrorClass {
        let nsError = error as NSError
        if nsError.domain == CBATTErrorDomain {
            // ATT status codes are a single byte on the wire. `.success` is
            // never an error, so a zero here is a CoreBluetooth oddity, not a
            // pump answer: report it as a plain failure.
            let code = nsError.code
            guard code > 0, code <= 0xFF else { return .terminal }
            switch CBATTError.Code(rawValue: code) {
            case .some(.insufficientAuthentication), .some(.insufficientEncryption):
                return .pairingRequired(code: UInt8(code))
            case .some(.insufficientAuthorization):
                return .authorizationRequired(code: UInt8(code))
            default:
                return .pumpRefused(code: UInt8(code))
            }
        }
        if nsError.domain == CBErrorDomain {
            switch CBError.Code(rawValue: nsError.code) {
            case .some(.peripheralDisconnected),
                 .some(.connectionTimeout),
                 .some(.connectionFailed),
                 .some(.notConnected):
                return .linkLost(bonding: nil)
            case .some(.encryptionTimedOut):
                return .linkLost(bonding: .notCompleted)
            case .some(.peerRemovedPairingInformation):
                return .linkLost(bonding: .peerForgotBond)
            case .some(.tooManyLEPairedDevices):
                return .linkLost(bonding: .tooManyPairedDevices)
            default:
                return .terminal
            }
        }
        return .terminal
    }

    static func result(for error: Error) -> BleResult {
        result(of: classify(error))
    }

    static func result(of classification: BleErrorClass) -> BleResult {
        switch classification {
        case let .pairingRequired(code), let .authorizationRequired(code), let .pumpRefused(code):
            // The status byte goes back unchanged. The engine reads 0x05 and
            // 0x0F as "the link must be encrypted, bond first" and anything at
            // or above 0x80 as the pump's own error, so handing the code
            // through is exactly what makes a pairing prompt legible as
            // something other than a refusal. The transport then stops: one
            // answer, no retry.
            return .status(code: code)
        case .linkLost:
            // Pairing that failed arrives as a disconnect, and that is the
            // truth of it: the link is gone. `.failed` would read as terminal
            // and would hide a bond the user can still complete on a second
            // attempt; why it went is in `bondingState`, for the UI.
            return .disconnected
        case .terminal:
            return .failed
        }
    }
}

/// The bonding state machine, kept apart from the radio so it can be read —
/// and tested — on its own.
///
/// Every transition is driven by something CoreBluetooth actually reports.
/// There is no callback for "the user tapped Pair", so success is inferred the
/// only way it can be: the pump answered an ATT request that it had just
/// refused for want of encryption.
struct BondingMonitor {
    enum Event: Equatable {
        /// An operation completed with no error.
        case operationSucceeded
        /// An error came back for an operation, already classified.
        case operationFailed(BleErrorClass)
        /// The link dropped, with whatever CoreBluetooth said about it.
        case disconnected(BleErrorClass?)
        /// A fresh connect attempt is starting.
        case connecting
    }

    private(set) var state: BondingState = .unknown

    /// Applies `event`, and returns the new state only when it changed, so a
    /// caller can publish transitions without filtering duplicates.
    @discardableResult
    mutating func apply(_ event: Event) -> BondingState? {
        let next = Self.next(from: state, for: event)
        guard next != state else { return nil }
        state = next
        return next
    }

    private static func next(from state: BondingState, for event: Event) -> BondingState {
        switch event {
        case .connecting:
            // A new attempt: a prompt from the last one is gone, and a past
            // failure should not be reported as this attempt's. A bond,
            // though, survives — iOS keeps it across connections and reboots.
            switch state {
            case .bonded: return .bonded
            case .unknown, .pairing, .failed: return .unknown
            }

        case .operationFailed(.pairingRequired):
            // Even from `.bonded`: if the peripheral is asking again, the link
            // is not encrypted now, whatever was true a moment ago.
            return .pairing

        case .operationSucceeded,
             .operationFailed(.pumpRefused),
             .operationFailed(.authorizationRequired):
            // The pump answered at the ATT layer, which it only does once the
            // security gate it just failed us on is satisfied. A refusal is as
            // good a proof of an encrypted link as a success.
            return state == .pairing ? .bonded : state

        case let .operationFailed(.linkLost(bonding)),
             let .disconnected(.some(.linkLost(bonding))):
            if let bonding { return .failed(bonding) }
            return state == .pairing ? .failed(.linkLost) : state

        case .operationFailed(.terminal), .disconnected(.some(.terminal)):
            return state

        case .disconnected(.none):
            // A clean disconnect. It costs the prompt, not the bond.
            return state == .pairing ? .failed(.linkLost) : state

        case .disconnected(.some(.pairingRequired)),
             .disconnected(.some(.authorizationRequired)),
             .disconnected(.some(.pumpRefused)):
            // Not a shape CoreBluetooth produces; nothing to conclude.
            return state
        }
    }
}

// MARK: - Serialising access

/// A first-come queue in front of the radio.
///
/// The engine issues one operation at a time, but nothing in the protocol
/// promises that, and CoreBluetooth has exactly one pending slot per
/// operation kind. Rather than drop or interleave, callers wait their turn.
private actor OperationGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard busy else {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

// MARK: - Transport

/// A `BleTransport` over CoreBluetooth.
///
/// ## The one rule
///
/// This type never retries. A timeout is handed back as `.timeout`, a dropped
/// link as `.disconnected`, and that is the end of it. Only the engine knows
/// whether the operation it asked for is safe to repeat — a write that timed
/// out may already have reached the pump, and `PumpHost` refuses a byte-for-byte
/// resend for exactly that reason. A retry hidden down here would defeat that
/// check without anyone seeing it.
///
/// ## Addresses
///
/// CoreBluetooth does not expose MAC addresses; it identifies a peripheral by
/// a per-app `UUID` that is stable for the life of the pairing. The driver
/// contract speaks in six-byte `DeviceAddress`es, so the first six bytes of
/// that `UUID` stand in for one. The mapping is recorded while scanning and
/// again on every advertisement, which is how `.connect(address:)` finds its
/// peripheral. Pass `knownPeripherals:` to restore it after a relaunch.
///
/// ## Threading
///
/// Every mutable field below is touched only on `queue`, which is also the
/// CoreBluetooth delegate queue, so the delegate callbacks and the operation
/// bookkeeping cannot race. The `@unchecked Sendable` is that invariant, not a
/// waiver of it.
public final class CoreBluetoothTransport: NSObject, BleTransport, @unchecked Sendable {
    /// How long an operation may stay unanswered before it is reported as
    /// `.timeout`. Never a retry budget: it fires once.
    public struct Timeouts: Sendable {
        public var connect: TimeInterval
        public var operation: TimeInterval

        public init(connect: TimeInterval = 20, operation: TimeInterval = 10) {
            self.connect = connect
            self.operation = operation
        }
    }

    /// Link supervision, decided by `LinkSupervisor` and only carried out
    /// here. Off by default: see that type for why.
    public typealias Supervision = LinkSupervisor.Settings

    private enum Kind {
        case connect
        case disconnect
        case read(CBUUID)
        case write(CBUUID)
        case notifyState(CBUUID)
    }

    private struct PendingOp {
        let token: UInt64
        let kind: Kind
        let continuation: CheckedContinuation<BleResult, Never>
    }

    private let queue = DispatchQueue(label: "PumpHostKit.CoreBluetoothTransport")
    private let gate = OperationGate()
    private let timeouts: Timeouts
    private let supervision: Supervision
    private var supervisor: LinkSupervisor
    private var probeTimer: DispatchSourceTimer?

    private var central: CBCentralManager!

    // All of the following are queue-confined.
    private var pending: PendingOp?
    private var nextToken: UInt64 = 1
    private var peripheral: CBPeripheral?
    private var characteristics: [String: CBCharacteristic] = [:]
    private var outstandingServiceDiscoveries = 0
    private var knownPeripherals: [Address: UUID] = [:]
    private var seenPeripherals: [UUID: CBPeripheral] = [:]
    private var readyWaiters: [(Bool) -> Void] = []
    /// Answers still owed by CoreBluetooth for operations this transport has
    /// already reported as `.timeout`, counted per characteristic. See
    /// `consumeStale`.
    private var staleAnswers: [CBUUID: Int] = [:]
    /// A disconnect callback caused by abandoning a connect attempt, which is
    /// bookkeeping rather than news about the link.
    private var suppressNextDisconnect = false
    private var scanContinuations: [UUID: AsyncStream<Advertisement>.Continuation] = [:]
    /// Everything the transport has worked out about pairing. Queue-confined
    /// like the rest; read from outside through `bondingState`.
    private var bonding = BondingMonitor()

    private let notificationContinuation: AsyncStream<PumpNotification>.Continuation
    private let bondingContinuation: AsyncStream<BondingState>.Continuation

    /// Notifications pushed by the peripheral, in arrival order.
    public let notifications: AsyncStream<PumpNotification>

    /// Bonding state as it changes, for a UI that has to tell the user to
    /// enter the code on the pump's screen.
    ///
    /// Deliberately not part of `BleTransport`: that protocol is about
    /// operations and is shared with the in-process doubles, which have no
    /// pairing model at all. Nothing in the engine or the host needs this —
    /// the pairing *result* already reaches the engine as the ATT status —
    /// so it stays on the one implementation that has something to say.
    ///
    /// Only transitions are published; the current value is `bondingState`.
    public let bondingStates: AsyncStream<BondingState>

    /// - Parameters:
    ///   - knownPeripherals: addresses seen in an earlier run, so a connect can
    ///     be attempted without scanning first.
    ///   - restoreIdentifier: CoreBluetooth state-restoration identifier, for a
    ///     host that must survive being backgrounded.
    public init(
        timeouts: Timeouts = Timeouts(),
        supervision: Supervision = .off,
        knownPeripherals: [Address: UUID] = [:],
        restoreIdentifier: String? = nil
    ) {
        self.timeouts = timeouts
        self.supervision = supervision
        supervisor = LinkSupervisor(settings: supervision)
        var escaped: AsyncStream<PumpNotification>.Continuation?
        notifications = AsyncStream(bufferingPolicy: .unbounded) { escaped = $0 }
        notificationContinuation = escaped!
        var escapedBonding: AsyncStream<BondingState>.Continuation?
        // Newest-wins: a UI that is not listening yet wants the state the
        // link is in now, not a backlog of the ones it passed through.
        bondingStates = AsyncStream(bufferingPolicy: .bufferingNewest(16)) { escapedBonding = $0 }
        bondingContinuation = escapedBonding!
        super.init()
        self.knownPeripherals = knownPeripherals

        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
        if let restoreIdentifier {
            options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifier
        }
        central = CBCentralManager(delegate: self, queue: queue, options: options)
    }

    deinit {
        notificationContinuation.finish()
        bondingContinuation.finish()
        for continuation in scanContinuations.values { continuation.finish() }
    }

    /// What the transport has inferred about pairing, right now.
    ///
    /// `.unknown` means nothing has demanded an encrypted link yet. It does
    /// not mean "not bonded": iOS exposes no way to ask.
    public var bondingState: BondingState {
        queue.sync { bonding.state }
    }

    /// The address-to-identifier map as it stands, to persist and hand back to
    /// `init(knownPeripherals:)` next launch.
    public var peripheralIdentifiers: [Address: UUID] {
        queue.sync { knownPeripherals }
    }

    // MARK: Performing operations

    public func perform(_ op: BleOp) async -> BleResult {
        await gate.acquire()
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<BleResult, Never>) in
            queue.async { self.begin(op, continuation) }
        }
        await gate.release()
        return result
    }

    /// Queue-confined. Registers the pending operation, arms its one-shot
    /// timeout, then starts the CoreBluetooth work.
    private func begin(_ op: BleOp, _ continuation: CheckedContinuation<BleResult, Never>) {
        dispatchPrecondition(condition: .onQueue(queue))

        switch op {
        case let .connect(address):
            start(.connect, continuation, timeout: timeouts.connect) { token in
                self.connect(address, token: token)
            }

        case .disconnect:
            guard let peripheral, peripheral.state != .disconnected else {
                // Nothing to tear down, and CoreBluetooth would never call
                // back, so this would otherwise sit until it timed out.
                characteristics.removeAll()
                staleAnswers.removeAll()
                self.peripheral = nil
                continuation.resume(returning: .done)
                return
            }
            start(.disconnect, continuation, timeout: timeouts.operation) { _ in
                self.central.cancelPeripheralConnection(peripheral)
            }

        case let .read(service, characteristic):
            guard let target = connectedCharacteristic(service, characteristic, continuation) else { return }
            start(.read(target.uuid), continuation, timeout: timeouts.operation) { _ in
                self.peripheral?.readValue(for: target)
            }

        case let .write(service, characteristic, data):
            guard let target = connectedCharacteristic(service, characteristic, continuation) else { return }
            if target.properties.contains(.write) {
                start(.write(target.uuid), continuation, timeout: timeouts.operation) { _ in
                    self.peripheral?.writeValue(data, for: target, type: .withResponse)
                }
            } else if target.properties.contains(.writeWithoutResponse) {
                // No acknowledgement exists for this one, so there is nothing
                // to wait for and nothing to time out.
                peripheral?.writeValue(data, for: target, type: .withoutResponse)
                continuation.resume(returning: .done)
            } else {
                continuation.resume(returning: .failed)
            }

        case let .subscribe(service, characteristic, kind):
            guard let target = connectedCharacteristic(service, characteristic, continuation) else { return }
            // CoreBluetooth picks notification or indication from the
            // characteristic's own properties; a driver asking for one the
            // peripheral does not offer is told so rather than quietly given
            // the other.
            let offered: CBCharacteristicProperties = kind == .indication ? .indicate : .notify
            guard target.properties.contains(offered) else {
                continuation.resume(returning: .failed)
                return
            }
            start(.notifyState(target.uuid), continuation, timeout: timeouts.operation) { _ in
                self.peripheral?.setNotifyValue(true, for: target)
            }

        case let .unsubscribe(service, characteristic):
            guard let target = connectedCharacteristic(service, characteristic, continuation) else { return }
            start(.notifyState(target.uuid), continuation, timeout: timeouts.operation) { _ in
                self.peripheral?.setNotifyValue(false, for: target)
            }

        case .requestFastInterval:
            // iOS gives a central no say in connection parameters; the
            // peripheral proposes and the system decides. The contract calls
            // this best-effort and accepts `.done` when it was ignored.
            continuation.resume(returning: .done)
        }
    }

    private func start(
        _ kind: Kind,
        _ continuation: CheckedContinuation<BleResult, Never>,
        timeout: TimeInterval,
        work: @escaping (UInt64) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(queue))
        let token = nextToken
        nextToken &+= 1
        pending = PendingOp(token: token, kind: kind, continuation: continuation)
        // While an operation runs it is a better liveness test than any
        // probe, and it owns the error, so the supervisor stands down.
        supervisor.operationStarted()

        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, let op = self.pending, op.token == token else { return }
            // One shot, and the only thing that happens: the engine decides
            // what a timeout means, so there is nothing to retry or clean up
            // on the pump's behalf.
            self.markStale(op.kind)
            self.finish(.timeout)
        }

        work(token)
    }

    /// CoreBluetooth has not been told the operation is over — it will still
    /// deliver the answer, late. Note that one is owed so the next operation
    /// on the same characteristic does not pick it up as its own.
    private func markStale(_ kind: Kind) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch kind {
        case let .read(uuid), let .write(uuid), let .notifyState(uuid):
            staleAnswers[uuid, default: 0] += 1
        case .connect:
            // Stop the stack trying to connect for a request nobody is
            // waiting on any more, and ignore the disconnect that causes.
            if let peripheral {
                suppressNextDisconnect = true
                central.cancelPeripheralConnection(peripheral)
            }
        case .disconnect:
            break
        }
    }

    /// True when this callback is the late answer to an operation already
    /// reported as `.timeout`, and so must be dropped rather than handed to
    /// whatever is pending now.
    private func consumeStale(_ uuid: CBUUID) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let owed = staleAnswers[uuid], owed > 0 else { return false }
        staleAnswers[uuid] = owed == 1 ? nil : owed - 1
        return true
    }

    /// Classifies a CoreBluetooth error, shows it to the bonding monitor, and
    /// hands back the result for the operation that provoked it. One answer,
    /// whatever it says: nothing here starts the operation again.
    private func resolve(_ error: Error) -> BleResult {
        dispatchPrecondition(condition: .onQueue(queue))
        let classification = BleErrorMapping.classify(error)
        note(.operationFailed(classification))
        return BleErrorMapping.result(of: classification)
    }

    /// The same for a callback that may have succeeded, so that a success
    /// after a pairing prompt is seen as the proof of bonding that it is.
    private func resolve(_ error: Error?, success: @autoclosure () -> BleResult) -> BleResult {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let error else {
            note(.operationSucceeded)
            return success()
        }
        return resolve(error)
    }

    private func note(_ event: BondingMonitor.Event) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let state = bonding.apply(event) else { return }
        bondingContinuation.yield(state)
    }

    private func finish(_ result: BleResult) {
        dispatchPrecondition(condition: .onQueue(queue))
        supervisor.operationFinished()
        guard let op = pending else { return }
        pending = nil
        op.continuation.resume(returning: result)
    }

    /// The live `CBCharacteristic` for a declared pair, or an immediate
    /// answer saying why there is not one.
    private func connectedCharacteristic(
        _ service: Uuid,
        _ characteristic: Uuid,
        _ continuation: CheckedContinuation<BleResult, Never>
    ) -> CBCharacteristic? {
        guard let peripheral, peripheral.state == .connected else {
            continuation.resume(returning: .disconnected)
            return nil
        }
        guard let target = characteristics[Self.key(CBUUID(osaid: service), CBUUID(osaid: characteristic))] else {
            // Discovery ran and this is not on the device. A missing
            // characteristic is not a link problem, so it is not `.disconnected`.
            continuation.resume(returning: .failed)
            return nil
        }
        return target
    }

    private static func key(_ service: CBUUID, _ characteristic: CBUUID) -> String {
        "\(service.uuidString)/\(characteristic.uuidString)"
    }

    // MARK: Connecting

    // MARK: - Link supervision

    private func beginSupervision() {
        dispatchPrecondition(condition: .onQueue(queue))
        supervisor.linkCameUp(at: Date())
        probeTimer?.cancel()
        guard let interval = supervision.probeInterval ?? supervision.maximumAge else { return }
        let tick = min(interval, 30)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + tick, repeating: tick)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.carry(self.supervisor.tick(at: Date()))
        }
        probeTimer = timer
        timer.resume()
    }

    private func endSupervision() {
        dispatchPrecondition(condition: .onQueue(queue))
        probeTimer?.cancel()
        probeTimer = nil
    }

    /// Do what the supervisor decided, and nothing else.
    private func carry(_ decision: LinkSupervisor.Decision) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let peripheral, peripheral.state == .connected else { return }
        switch decision {
        case .wait:
            break
        case .probe:
            peripheral.readRSSI()
        case .drop:
            endSupervision()
            central.cancelPeripheralConnection(peripheral)
        }
    }

    private func connect(_ address: Address, token: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        whenPoweredOn { [weak self] ready in
            guard let self, self.pending?.token == token else { return }
            guard ready else {
                self.finish(.failed)
                return
            }
            guard let target = self.resolve(address) else {
                // Never scanned, never connected: the host has no way to name
                // this device to CoreBluetooth. Scan first.
                self.finish(.failed)
                return
            }
            self.characteristics.removeAll()
            self.staleAnswers.removeAll()
            self.note(.connecting)
            self.peripheral = target
            target.delegate = self
            if target.state == .connected {
                // Already up from an earlier run of the host; re-read the GATT
                // table rather than asking for a connection that would not
                // call back.
                target.discoverServices(nil)
            } else {
                self.central.connect(target, options: nil)
            }
        }
    }

    /// Peripherals iOS already holds a connection to, as advertisements.
    ///
    /// A bonded device that something else on the phone is still connected to
    /// does not advertise, so no amount of scanning will find it. This is the
    /// only way to see it: CoreBluetooth hands back the live peripherals for
    /// a set of services, and `peripheral.name` carries what the advertised
    /// name carried. Each one is recorded exactly as a scan result would be,
    /// so the caller can put it to the driver and bind the answer.
    public func connected(withServices services: [Uuid]) -> [Advertisement] {
        let uuids = services.map { CBUUID(string: $0.uuidString) }
        return queue.sync {
            central.retrieveConnectedPeripherals(withServices: uuids).map { peripheral in
                seenPeripherals[peripheral.identifier] = peripheral
                let advertisement = Self.advertisement(from: peripheral, [:])
                knownPeripherals[advertisement.address] = peripheral.identifier
                return advertisement
            }
        }
    }

    /// Whether a connect to `address` has a peripheral to aim at.
    public func knows(_ address: Address) -> Bool {
        queue.sync { knownPeripherals[address] != nil }
    }

    /// Say that a driver-space address names the peripheral an advertisement
    /// came from.
    ///
    /// CoreBluetooth hides the MAC, so this transport invents an address from
    /// the per-app identifier. A driver that addresses its device by its real
    /// hardware address — many must, because the address is part of what they
    /// authenticate with — then names something no scan here can resolve. The
    /// app is the only layer that can recognise its own device in a scan, so
    /// it says here that the two addresses are one peripheral.
    ///
    /// Returns false when `advertised` is itself unknown, so a caller that
    /// bound nothing can say so instead of failing later at connect time.
    @discardableResult
    public func bind(_ address: Address, toAdvertised advertised: Address) -> Bool {
        queue.sync {
            guard let identifier = knownPeripherals[advertised] else { return false }
            knownPeripherals[address] = identifier
            return true
        }
    }

    /// The peripheral for `address`, always by its stored identifier.
    ///
    /// This is what lets a bond survive. iOS keeps the bond against the
    /// peripheral's identity, so a connect must name the identifier learned
    /// earlier — from `knownPeripherals`, from an advertisement, or from
    /// `retrievePeripherals` after a relaunch — and never go looking for a
    /// fresh one by scanning again. Nothing on this path discards or replaces
    /// an identifier, so a second connection reuses the first one's bond and
    /// the user is not asked for the code twice.
    private func resolve(_ address: Address) -> CBPeripheral? {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let identifier = knownPeripherals[address] else { return nil }
        if let seen = seenPeripherals[identifier] { return seen }
        guard let retrieved = central.retrievePeripherals(withIdentifiers: [identifier]).first else {
            return nil
        }
        seenPeripherals[identifier] = retrieved
        return retrieved
    }

    private func whenPoweredOn(_ body: @escaping (Bool) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch central.state {
        case .poweredOn:
            body(true)
        case .unknown, .resetting:
            // Not settled yet. The operation's own timeout bounds this wait.
            readyWaiters.append(body)
        default:
            body(false)
        }
    }

    // MARK: Scanning

    /// Advertisements as they arrive, optionally pre-filtered by a driver's
    /// own `BleMatch`.
    ///
    /// The stream stops scanning when it is torn down. Each advertisement also
    /// records its peripheral, so a `DeviceAddress` taken from one can later be
    /// handed to `.connect`.
    public func scan(matching match: BleMatch? = nil) -> AsyncStream<Advertisement> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.queue.async { self.endScan(id) }
            }
            queue.async { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                self.scanContinuations[id] = continuation
                self.whenPoweredOn { ready in
                    guard ready else {
                        continuation.finish()
                        return
                    }
                    guard self.scanContinuations[id] != nil else { return }
                    let services = match?.serviceUuids.map { CBUUID(osaid: $0) }
                    self.central.scanForPeripherals(
                        withServices: (services?.isEmpty ?? true) ? nil : services,
                        options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
                    )
                }
            }
        }
    }

    /// Stop every scan this transport started.
    public func stopScan() {
        queue.async {
            for (id, continuation) in self.scanContinuations {
                self.scanContinuations[id] = nil
                continuation.finish()
            }
            self.central.stopScan()
        }
    }

    private func endScan(_ id: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        scanContinuations[id] = nil
        if scanContinuations.isEmpty, central.state == .poweredOn {
            central.stopScan()
        }
    }
}

// MARK: - A scanner on its own

/// Finding a pump, for a caller that has no transport yet.
///
/// Thin on purpose: it owns a `CoreBluetoothTransport` and exposes only the
/// scan half, so discovery can run before anything is connected. The addresses
/// it hands back work with `transport`, which is the same object the host will
/// go on to use.
public final class BluetoothScanner: Sendable {
    public let transport: CoreBluetoothTransport

    public init(transport: CoreBluetoothTransport = CoreBluetoothTransport()) {
        self.transport = transport
    }

    /// Advertisements matching `match`, or all of them when it is nil.
    public func advertisements(matching match: BleMatch? = nil) -> AsyncStream<Advertisement> {
        transport.scan(matching: match)
    }

    /// The first advertisement a linked driver claims, with the match the
    /// registry made. Stops scanning once it has one.
    ///
    /// The registry is the one in the bindings — whatever `drivers()` says was
    /// compiled into this build — so there is no host-side driver list to keep
    /// in step with it.
    public func firstMatch() async -> (advertisement: Advertisement, match: DriverMatch)? {
        for await advertisement in transport.scan() {
            if let match = matchAdvertisement(advertisement: advertisement).first {
                transport.stopScan()
                return (advertisement, match)
            }
        }
        return nil
    }

    public func stop() { transport.stopScan() }
}

// MARK: - CBCentralManagerDelegate

extension CoreBluetoothTransport: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let ready = central.state == .poweredOn
        if central.state == .unknown || central.state == .resetting { return }
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters { waiter(ready) }

        if !ready {
            // The radio went away under us. Anything in flight may or may not
            // have reached the pump; `.disconnected` says exactly that.
            characteristics.removeAll()
            staleAnswers.removeAll()
            if pending != nil { finish(.disconnected) }
        }
    }

    public func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {
        seenPeripherals[peripheral.identifier] = peripheral
        let advertisement = Self.advertisement(from: peripheral, advertisementData, rssi: rssi)
        knownPeripherals[advertisement.address] = peripheral.identifier
        for continuation in scanContinuations.values {
            continuation.yield(advertisement)
        }
    }

    static func advertisement(
        from peripheral: CBPeripheral,
        _ data: [String: Any],
        rssi: NSNumber = -127
    ) -> Advertisement {
        let name = (data[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let services = (data[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .compactMap { Uuid(widening: $0) }
        let blob = (data[CBAdvertisementDataManufacturerDataKey] as? Data) ?? Data()
        var manufacturer: UInt16?
        if blob.count >= 2 {
            let bytes = [UInt8](blob.prefix(2))
            // Company identifiers are little-endian on the wire.
            manufacturer = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        }
        return Advertisement(
            address: deviceAddress(for: peripheral.identifier),
            name: name,
            serviceUuids: services,
            manufacturerId: manufacturer,
            manufacturerData: blob,
            rssi: Int8(clamping: rssi.intValue)
        )
    }

    /// CoreBluetooth hides the MAC, so the first six bytes of the stable
    /// per-app identifier stand in for one.
    static func deviceAddress(for identifier: UUID) -> Address {
        let uuid = identifier.uuid
        return Data([uuid.0, uuid.1, uuid.2, uuid.3, uuid.4, uuid.5])
    }

    public func centralManager(_: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard case .connect = pending?.kind else { return }
        // A connection is not usable until the host knows the GATT table, so
        // discovery is part of connecting rather than a separate step the
        // driver has to remember.
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    public func centralManager(
        _: CBCentralManager,
        didFailToConnect _: CBPeripheral,
        error: Error?
    ) {
        guard case .connect = pending?.kind else { return }
        guard let error else {
            finish(.failed)
            return
        }
        finish(resolve(error))
    }

    public func centralManager(
        _: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        endSupervision()
        let askedForIt = supervisor.linkWentDown()
        characteristics.removeAll()
        staleAnswers.removeAll()
        // The only place pairing reports its own outcome: a cancelled dialog,
        // a wrong code and a pump that gave up waiting all arrive here as a
        // disconnect carrying `CBError.encryptionTimedOut`, and a pump that
        // has forgotten the bond as `peerRemovedPairingInformation`. There is
        // no success callback to match them; success is the pump answering.
        note(.disconnected(error.map(BleErrorMapping.classify)))
        if suppressNextDisconnect {
            suppressNextDisconnect = false
            return
        }
        // A disconnect the supervisor provoked belongs to nobody: whatever
        // was in flight, if anything, is answered by the drop itself.
        if askedForIt { return }
        guard let op = pending else { return }
        switch op.kind {
        case .disconnect:
            finish(.done)
        default:
            // Whatever was in flight, the link is gone and the host cannot
            // know whether the pump acted. Say so and let the engine decide.
            finish(.disconnected)
        }
    }

    public func centralManager(_: CBCentralManager, willRestoreState _: [String: Any]) {
        // Nothing to restore: the engine re-establishes its own session, and
        // guessing at half-finished work here would be the retry this
        // transport must never do.
    }
}

// MARK: - CBPeripheralDelegate

extension CoreBluetoothTransport: CBPeripheralDelegate {
    /// The link probe answered, so the link is alive. Nothing waits on this;
    /// it only clears the mark that the next probe would have judged.
    public func peripheral(_ peripheral: CBPeripheral, didReadRSSI _: NSNumber, error: Error?) {
        guard peripheral.identifier == self.peripheral?.identifier else { return }
        carry(supervisor.probeAnswered(failed: error != nil))
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard case .connect = pending?.kind else { return }
        if let error {
            finish(resolve(error))
            return
        }
        let services = peripheral.services ?? []
        guard !services.isEmpty else {
            finish(.failed)
            return
        }
        outstandingServiceDiscoveries = services.count
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    public func peripheral(
        _: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard case .connect = pending?.kind else { return }
        if let error {
            outstandingServiceDiscoveries = 0
            finish(resolve(error))
            return
        }
        for characteristic in service.characteristics ?? [] {
            characteristics[Self.key(service.uuid, characteristic.uuid)] = characteristic
        }
        outstandingServiceDiscoveries -= 1
        if outstandingServiceDiscoveries <= 0 {
            // The link is usable from here, so this is where watching it
            // starts — not at `didConnect`, which is only half a connection.
            beginSupervision()
            finish(.done)
        }
    }

    public func peripheral(
        _: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        // Two very different things arrive here: the answer to a read we
        // asked for, and a notification the pump pushed on its own.
        if consumeStale(characteristic.uuid) { return }

        if case let .read(uuid) = pending?.kind, uuid == characteristic.uuid {
            finish(resolve(error, success: .data(bytes: characteristic.value ?? Data())))
            return
        }

        // Only a subscribed characteristic pushes on its own. Without this,
        // a read reply that arrived after its timeout would be handed to the
        // engine as something the pump said unprompted.
        guard characteristic.isNotifying,
              error == nil,
              let value = characteristic.value,
              let service = characteristic.service.flatMap({ Uuid(widening: $0.uuid) }),
              let uuid = Uuid(widening: characteristic.uuid)
        else { return }

        notificationContinuation.yield(
            PumpNotification(service: service, characteristic: uuid, data: value)
        )
    }

    public func peripheral(
        _: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if consumeStale(characteristic.uuid) { return }
        guard case let .write(uuid) = pending?.kind, uuid == characteristic.uuid else { return }
        finish(resolve(error, success: .done))
    }

    public func peripheral(
        _: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if consumeStale(characteristic.uuid) { return }
        guard case let .notifyState(uuid) = pending?.kind, uuid == characteristic.uuid else { return }
        // Subscribing is often the first thing to touch an encrypted
        // attribute, so this is a common way for the pairing sheet to appear.
        finish(resolve(error, success: .done))
    }
}

#endif

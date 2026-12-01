import XCTest
@testable import AdapterTrio

#if canImport(CoreBluetooth)
import CoreBluetooth
#endif

#if canImport(CryptoKit)
import CryptoKit
#endif

#if canImport(Security)
import Security
#endif

// Everything here runs without a pump. What needs hardware is listed at the
// bottom of the file, with why.

// MARK: - UUID conversion

#if canImport(CoreBluetooth)
final class BluetoothUUIDConversionTests: XCTestCase {
    func testA128BitUUIDSurvivesTheRoundTrip() throws {
        let original = try XCTUnwrap(Uuid.uuid("fb349b5f-8000-0080-0010-000000000000"))
        let converted = try XCTUnwrap(Uuid(widening: CBUUID(osaid: original)))
        XCTAssertEqual(converted, original)
    }

    func testABaseUUIDSurvivesTheRoundTripWhicheverWidthItTakes() throws {
        // A Bluetooth-base UUID can reach us written out in full or as its
        // two-byte alias, and CoreBluetooth is free to hand back either. The
        // driver contract only ever sees 128 bits, so both have to widen to
        // the same value.
        let original = try XCTUnwrap(Uuid.uuid("0000180a-0000-1000-8000-00805f9b34fb"))
        XCTAssertEqual(try XCTUnwrap(Uuid(widening: CBUUID(osaid: original))), original)
        XCTAssertEqual(try XCTUnwrap(Uuid(widening: CBUUID(string: "180A"))), original)
        XCTAssertEqual(CBUUID(osaid: original), CBUUID(string: "180A"))
    }

    func testAShortCBUUIDWidensIntoTheBluetoothBase() throws {
        let widened = try XCTUnwrap(Uuid(widening: CBUUID(string: "2A19")))
        XCTAssertEqual(widened.uuidString, "00002a19-0000-1000-8000-00805f9b34fb")
    }

    func testA32BitCBUUIDWidensIntoTheBluetoothBase() throws {
        let widened = try XCTUnwrap(Uuid(widening: CBUUID(string: "12345678")))
        XCTAssertEqual(widened.uuidString, "12345678-0000-1000-8000-00805f9b34fb")
    }

    func testEveryDeclaredCharacteristicConvertsBothWays() throws {
        // The driver's real table, from the registry, as the one place this
        // mapping has to hold.
        for entry in anyDriverInfo.gatt {
            XCTAssertEqual(try XCTUnwrap(Uuid(widening: CBUUID(osaid: entry.service))), entry.service, entry.name)
            XCTAssertEqual(
                try XCTUnwrap(Uuid(widening: CBUUID(osaid: entry.characteristic))),
                entry.characteristic,
                entry.name
            )
        }
    }

    func testDeviceAddressFromAPeripheralIdentifierIsStableAndSixBytes() throws {
        let identifier = try XCTUnwrap(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        let address = CoreBluetoothTransport.deviceAddress(for: identifier)
        XCTAssertEqual(address, Data([0x01, 0x23, 0x45, 0x67, 0x89, 0xAB]))
        // Six bytes is what `Address` has to be: the Rust side length-checks
        // it and refuses anything else.
        XCTAssertEqual(address.count, 6)
        XCTAssertEqual(address.uuidString, "0123456789ab")
        // Stable for the life of the pairing, which is what makes it usable as
        // the address `.connect` is given.
        XCTAssertEqual(address, CoreBluetoothTransport.deviceAddress(for: identifier))
        XCTAssertNotEqual(address, CoreBluetoothTransport.deviceAddress(for: UUID()))
    }
}

// MARK: - Error mapping

final class BleErrorMappingTests: XCTestCase {
    func testANonZeroATTStatusBecomesStatus() {
        let error = NSError(domain: CBATTErrorDomain, code: 0x05, userInfo: nil)
        XCTAssertEqual(BleErrorMapping.result(for: error), .status(code: 5))
    }

    func testADroppedLinkBecomesDisconnected() {
        for code in [
            CBError.peripheralDisconnected, .connectionTimeout, .connectionFailed, .notConnected
        ] {
            let error = NSError(domain: CBErrorDomain, code: code.rawValue, userInfo: nil)
            XCTAssertEqual(BleErrorMapping.result(for: error), .disconnected, "\(code.rawValue)")
        }
    }

    func testAnythingElseBecomesFailed() {
        XCTAssertEqual(BleErrorMapping.result(for: CocoaError(.fileNoSuchFile)), .failed)
        // An ATT "success" is not an answer from the pump.
        XCTAssertEqual(
            BleErrorMapping.result(for: NSError(domain: CBATTErrorDomain, code: 0, userInfo: nil)),
            .failed
        )
    }

    func testNothingInTheMappingProducesARetry() {
        // There is no `.retry` in `BleResult`, and the transport never loops.
        // This test is the record of that: every mapped error is terminal.
        let results: [BleResult] = [
            BleErrorMapping.result(for: NSError(domain: CBATTErrorDomain, code: 3, userInfo: nil)),
            BleErrorMapping.result(for: NSError(
                domain: CBErrorDomain,
                code: CBError.peripheralDisconnected.rawValue,
                userInfo: nil
            )),
            BleErrorMapping.result(for: CocoaError(.fileNoSuchFile))
        ]
        for result in results {
            switch result {
            case .status, .disconnected, .failed: break
            default: XCTFail("unexpected \(result)")
            }
        }
    }

    func testEveryClassificationStillLeavesTheDecisionToTheEngine() {
        // The no-retry rule, stated over the classification rather than over
        // one error: whatever a CoreBluetooth error is classified as, it
        // becomes exactly one of the three terminal-for-the-transport results.
        // There is no classification that loops, defers, or asks for another
        // go — a pairing prompt included.
        let classifications: [BleErrorClass] = [
            .pairingRequired(code: 0x05),
            .pairingRequired(code: 0x0F),
            .authorizationRequired(code: 0x08),
            .pumpRefused(code: 0x8A),
            .linkLost(bonding: nil),
            .linkLost(bonding: .notCompleted),
            .linkLost(bonding: .peerForgotBond),
            .linkLost(bonding: .tooManyPairedDevices),
            .terminal
        ]
        for classification in classifications {
            switch BleErrorMapping.result(of: classification) {
            case .status, .disconnected, .failed: break
            default: XCTFail("unexpected result for \(classification)")
            }
        }
    }
}

// MARK: - Pairing and bonding

/// Which ATT codes mean "the OS is pairing", which mean "the pump said no",
/// and which mean neither.
final class PairingClassificationTests: XCTestCase {
    private func attError(_ code: CBATTError.Code) -> NSError {
        NSError(domain: CBATTErrorDomain, code: code.rawValue, userInfo: nil)
    }

    private func cbError(_ code: CBError.Code) -> NSError {
        NSError(domain: CBErrorDomain, code: code.rawValue, userInfo: nil)
    }

    func testTheTwoSecurityStatusesAreReadAsPairingRatherThanRefusal() {
        // 0x05 and 0x0F are what a peripheral sends when the link has to be
        // encrypted. On iOS they are also the moment the system pairing sheet
        // goes up, so they are not the pump refusing anything.
        XCTAssertEqual(
            BleErrorMapping.classify(attError(.insufficientAuthentication)),
            .pairingRequired(code: 0x05)
        )
        XCTAssertEqual(
            BleErrorMapping.classify(attError(.insufficientEncryption)),
            .pairingRequired(code: 0x0F)
        )
    }

    func testAuthorizationIsNotAPairingPrompt() {
        // 0x08 is an application-level credential, not a security level:
        // CoreBluetooth starts no pairing for it and the driver answers it by
        // trying the next password. Classified apart from both so neither the
        // bonding state nor the UI claims a dialog that is not there.
        XCTAssertEqual(
            BleErrorMapping.classify(attError(.insufficientAuthorization)),
            .authorizationRequired(code: 0x08)
        )
    }

    func testAnyOtherATTStatusIsThePumpRefusing() {
        for code in [CBATTError.Code.readNotPermitted, .writeNotPermitted, .requestNotSupported,
                     .attributeNotFound, .unlikelyError, .insufficientEncryptionKeySize]
        {
            XCTAssertEqual(
                BleErrorMapping.classify(attError(code)),
                .pumpRefused(code: UInt8(code.rawValue)),
                "\(code.rawValue)"
            )
        }
        // The pump's own error range, which starts at 0x80, lands here too.
        XCTAssertEqual(
            BleErrorMapping.classify(NSError(domain: CBATTErrorDomain, code: 0x8B, userInfo: nil)),
            .pumpRefused(code: 0x8B)
        )
    }

    func testAPairingErrorGoesBackAsTheATTCodeItself() {
        // What the engine sees. The driver contract classifies 0x05 and 0x0F
        // as "bond first" and anything from 0x80 up as the pump's own error,
        // so handing the byte through unchanged is what makes a pairing prompt
        // legible as something other than a refusal — and `.failed`, which
        // reads as terminal, is what it must not be.
        XCTAssertEqual(
            BleErrorMapping.result(for: attError(.insufficientAuthentication)),
            .status(code: 0x05)
        )
        XCTAssertEqual(
            BleErrorMapping.result(for: attError(.insufficientEncryption)),
            .status(code: 0x0F)
        )
        XCTAssertEqual(
            BleErrorMapping.result(for: attError(.insufficientAuthorization)),
            .status(code: 0x08)
        )
    }

    func testPairingThatFailedIsALinkThatWentAwayAndNotAPlainFailure() {
        // Every one of these arrives as a disconnect, and `.failed` would read
        // as terminal for a bond the user can still complete next time.
        for (code, reason) in [
            (CBError.Code.encryptionTimedOut, BondingFailure.notCompleted),
            (.peerRemovedPairingInformation, .peerForgotBond),
            (.tooManyLEPairedDevices, .tooManyPairedDevices)
        ] {
            XCTAssertEqual(
                BleErrorMapping.classify(cbError(code)),
                .linkLost(bonding: reason),
                "\(code.rawValue)"
            )
            XCTAssertEqual(BleErrorMapping.result(for: cbError(code)), .disconnected, "\(code.rawValue)")
        }
        // An ordinary drop carries no pairing news.
        XCTAssertEqual(
            BleErrorMapping.classify(cbError(.peripheralDisconnected)),
            .linkLost(bonding: nil)
        )
    }

    func testAnythingElseIsStillTerminal() {
        XCTAssertEqual(BleErrorMapping.classify(CocoaError(.fileNoSuchFile)), .terminal)
        XCTAssertEqual(BleErrorMapping.classify(cbError(.invalidHandle)), .terminal)
        XCTAssertEqual(
            BleErrorMapping.classify(NSError(domain: CBATTErrorDomain, code: 0, userInfo: nil)),
            .terminal
        )
    }
}

/// The bonding state machine on its own: no radio, no peripheral, just the
/// transitions CoreBluetooth can actually drive.
final class BondingMonitorTests: XCTestCase {
    private var monitor = BondingMonitor()

    func testNothingIsClaimedBeforeAnythingHasAskedForEncryption() {
        // iOS cannot be asked whether a bond exists, so silence is `.unknown`
        // rather than "not bonded".
        XCTAssertEqual(monitor.state, .unknown)
        XCTAssertNil(monitor.apply(.operationSucceeded))
        XCTAssertEqual(monitor.state, .unknown)
        XCTAssertNil(monitor.apply(.connecting))
        XCTAssertEqual(monitor.state, .unknown)
    }

    func testASecurityStatusMeansTheSystemDialogIsUp() {
        XCTAssertEqual(monitor.apply(.operationFailed(.pairingRequired(code: 0x0F))), .pairing)
        XCTAssertTrue(monitor.state.isPairing)
        // A transition is published once, not on every repeat of the same
        // error — the user is already looking at the dialog.
        XCTAssertNil(monitor.apply(.operationFailed(.pairingRequired(code: 0x05))))
    }

    func testTheUserCompletingPairingIsVisibleOnlyAsThePumpAnswering() {
        // There is no "the user tapped Pair" callback. The proof is an ATT
        // answer to the request that was refused a moment ago.
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertEqual(monitor.apply(.operationSucceeded), .bonded)
        XCTAssertNil(monitor.apply(.operationSucceeded))
    }

    func testARefusalAfterPairingAlsoProvesTheLinkIsEncrypted() {
        // The pump answering "no" still means it answered, which it only does
        // past the security gate it just failed us on.
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertEqual(monitor.apply(.operationFailed(.pumpRefused(code: 0x8A))), .bonded)

        var other = BondingMonitor()
        other.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertEqual(other.apply(.operationFailed(.authorizationRequired(code: 0x08))), .bonded)
    }

    func testCancellingOrMistypingTheCodeArrivesAsOneDisconnect() {
        // Dismissing the sheet, typing the wrong number and letting the pump
        // give up are indistinguishable at this layer: all three come back as
        // a disconnect carrying `encryptionTimedOut`.
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertEqual(
            monitor.apply(.disconnected(.linkLost(bonding: .notCompleted))),
            .failed(.notCompleted)
        )
    }

    func testAPumpThatForgotTheBondIsReportedAsItself() {
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertEqual(
            monitor.apply(.disconnected(.linkLost(bonding: .peerForgotBond))),
            .failed(.peerForgotBond)
        )

        var full = BondingMonitor()
        XCTAssertEqual(
            full.apply(.disconnected(.linkLost(bonding: .tooManyPairedDevices))),
            .failed(.tooManyPairedDevices)
        )
    }

    func testAPlainDropDuringTheDialogTakesTheDialogWithIt() {
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertEqual(monitor.apply(.disconnected(nil)), .failed(.linkLost))
    }

    func testABondSurvivesADisconnectAndAReconnect() {
        // The point of requirement four: iOS keeps the bond, so a later
        // connection must not be reported as unpaired and must not be made to
        // look like a fresh pairing.
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        monitor.apply(.operationSucceeded)
        XCTAssertEqual(monitor.state, .bonded)
        XCTAssertNil(monitor.apply(.disconnected(nil)))
        XCTAssertNil(monitor.apply(.disconnected(.linkLost(bonding: nil))))
        XCTAssertNil(monitor.apply(.connecting))
        XCTAssertEqual(monitor.state, .bonded)
        XCTAssertNil(monitor.apply(.operationSucceeded))
        XCTAssertEqual(monitor.state, .bonded)
    }

    func testAPumpAskingAgainMeansPairingAgainEvenAfterABond() {
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        monitor.apply(.operationSucceeded)
        XCTAssertEqual(monitor.apply(.operationFailed(.pairingRequired(code: 0x0F))), .pairing)
    }

    func testANewAttemptDoesNotInheritTheLastOnesFailure() {
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        monitor.apply(.disconnected(.linkLost(bonding: .notCompleted)))
        XCTAssertEqual(monitor.apply(.connecting), .unknown)
        // And a stale dialog does not outlive its connection either.
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertEqual(monitor.apply(.connecting), .unknown)
    }

    func testNothingUnrelatedMovesTheState() {
        monitor.apply(.operationFailed(.pairingRequired(code: 0x05)))
        XCTAssertNil(monitor.apply(.operationFailed(.terminal)))
        XCTAssertNil(monitor.apply(.disconnected(.terminal)))
        XCTAssertNil(monitor.apply(.disconnected(.pumpRefused(code: 0x8A))))
        XCTAssertEqual(monitor.state, .pairing)
    }

    func testEveryFailureCanBeDescribedToSomeone() {
        // A UI has to be able to say something; these are the strings that
        // back "enter the code shown on your pump" and its unhappy siblings.
        for failure: BondingFailure in [.notCompleted, .peerForgotBond, .tooManyPairedDevices, .linkLost] {
            XCTAssertFalse(failure.description.isEmpty)
            XCTAssertFalse(BondingState.failed(failure).description.isEmpty)
        }
        XCTAssertFalse(BondingState.pairing.description.isEmpty)
    }
}
#endif

// MARK: - Keychain

#if canImport(Security)
final class KeychainStoreKeyTests: XCTestCase {
    // These need no keychain at all: they pin the naming and the protection
    // class, which is where a silent mistake would be worst.

    func testEverySlotHasADistinctStableKey() {
        let slots: [Slot] = [
            .session, .pendingSession, .counters, .nonceState,
            .driver(index: 0), .driver(index: 1), .driver(index: 255),
            .unrecognized(detail: "from a newer driver")
        ]
        let keys = slots.map(KeychainStore.key(for:))
        XCTAssertEqual(Set(keys).count, slots.count)
        XCTAssertEqual(KeychainStore.key(for: .session), "session")
        XCTAssertEqual(KeychainStore.key(for: .nonceState), "nonceState")
        XCTAssertEqual(KeychainStore.key(for: .driver(index: 7)), "driver.7")
        // Every slot the driver declares has a key, and they are all distinct.
        let declared = anyDriverInfo.slots.map { KeychainStore.key(for: $0.slot) }
        XCTAssertEqual(Set(declared).count, declared.count)
    }

    func testNamespacesDoNotCollide() {
        XCTAssertNotEqual(KeychainStore.service(for: "pump-a"), KeychainStore.service(for: "pump-b"))
        XCTAssertTrue(KeychainStore.service(for: "pump-a").hasSuffix("pump-a"))
    }

    func testSecretsAndCountersAreReadableWhileLockedButNeverLeaveTheDevice() {
        // The engine has to read a session key with the phone in a pocket, so
        // `WhenUnlocked` would break it; a counter restored from a backup
        // would roll a nonce back, so neither may be backed up.
        XCTAssertEqual(
            KeychainStore.accessibility(for: .secret),
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        XCTAssertEqual(
            KeychainStore.accessibility(for: .monotonic),
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        XCTAssertEqual(
            KeychainStore.accessibility(for: .plain),
            kSecAttrAccessibleAfterFirstUnlock
        )
        // A class from a driver newer than these bindings is not given weaker
        // protection than the ordinary one.
        XCTAssertEqual(
            KeychainStore.accessibility(for: .unrecognized(detail: "future")),
            kSecAttrAccessibleAfterFirstUnlock
        )
    }
}

final class KeychainStoreRoundTripTests: XCTestCase {
    private let namespace = "test.\(UUID().uuidString)"

    /// The data-protection keychain needs an entitlement this test binary may
    /// not have. When it does not, skip with the reason rather than failing
    /// something that is correct on device.
    private func makeStore() throws -> KeychainStore {
        do {
            // A read of a missing item succeeds even unentitled, so the probe
            // has to be a write.
            let store = KeychainStore(namespace: namespace)
            try store.probeWrite(dataProtection: true)
            return store
        } catch let error as KeychainError where error.isEntitlementProblem {
            // Opt-in: run the same code against the macOS file-based keychain
            // instead. Off by default because it writes into the developer's
            // login keychain and can raise an access dialog.
            if ProcessInfo.processInfo.environment["PUMPHOSTKIT_FILE_KEYCHAIN_TESTS"] == "1" {
                let store = KeychainStore(namespace: namespace, useDataProtectionKeychain: false)
                try store.probeWrite(dataProtection: false)
                return store
            }
            throw XCTSkip("""
            no data-protection keychain in this test process: \(error). \
            A `swift test` binary is not signed with a keychain-access group, \
            so the item API refuses it. KeychainStoreKeyTests covers what does \
            not need a keychain; set PUMPHOSTKIT_FILE_KEYCHAIN_TESTS=1 to run \
            this round trip against the macOS file keychain, or run it on device.
            """)
        }
    }

    override func tearDown() async throws {
        for dataProtection in [true, false] {
            let store = KeychainStore(namespace: namespace, useDataProtectionKeychain: dataProtection)
            for slot in [Slot.session, .pendingSession, .counters, .nonceState, .driver(index: 1)] {
                try? await store.erase(slot: slot)
            }
        }
    }

    func testStoreLoadEraseRoundTrip() async throws {
        let store = try makeStore()
        let value1 = try await store.load(slot: .session)
        XCTAssertNil(value1)

        try await store.store(Data([0xDE, 0xAD, 0xBE, 0xEF]), slot: .session, class: .secret)
        let value2 = try await store.load(slot: .session)
        XCTAssertEqual(value2, Data([0xDE, 0xAD, 0xBE, 0xEF]))

        try await store.store(Data([0x01]), slot: .session, class: .secret)
        let value3 = try await store.load(slot: .session)
        XCTAssertEqual(value3, Data([0x01]))

        try await store.erase(slot: .session)
        let value4 = try await store.load(slot: .session)
        XCTAssertNil(value4)
        // Erasing something that is not there is not an error.
        try await store.erase(slot: .session)
    }

    func testAMonotonicWriteIsVisibleAsSoonAsItReturns() async throws {
        let store = try makeStore()
        // The property that matters: no window where a reader can still see
        // the old counter after `store` has returned.
        for counter in UInt8(1) ... 20 {
            try await store.store(Data([counter]), slot: .counters, class: .monotonic)
            let value5 = try await store.load(slot: .counters)
            XCTAssertEqual(value5, Data([counter]))
        }
    }

    func testSlotsAreIndependentAndNamespacesAreIsolated() async throws {
        let store = try makeStore()
        try await store.store(Data([0x11]), slot: .counters, class: .monotonic)
        try await store.store(Data([0x22]), slot: .nonceState, class: .monotonic)
        try await store.store(Data([0x33]), slot: .driver(index: 1), class: .plain)
        let value6 = try await store.load(slot: .counters)
        XCTAssertEqual(value6, Data([0x11]))
        let value7 = try await store.load(slot: .nonceState)
        XCTAssertEqual(value7, Data([0x22]))
        let value8 = try await store.load(slot: .driver(index: 1))
        XCTAssertEqual(value8, Data([0x33]))

        let other = KeychainStore(
            namespace: "other.\(namespace)",
            useDataProtectionKeychain: store.usesDataProtectionKeychain
        )
        let value9 = try await other.load(slot: .counters)
        XCTAssertNil(value9)
    }

    func testItSatisfiesTheSecureStoreProtocol() async throws {
        let store: any SecureStore = try makeStore()
        try await store.store(Data([0x42]), slot: .driver(index: 1), class: .plain)
        let value10 = try await store.load(slot: .driver(index: 1))
        XCTAssertEqual(value10, Data([0x42]))
        try await store.erase(slot: .driver(index: 1))
    }
}

private extension KeychainStore {
    /// Write and remove a scratch item, to find out whether this process may
    /// use the keychain at all.
    func probeWrite(dataProtection: Bool) throws {
        let items = KeychainItems(
            service: KeychainStore.service(for: namespace),
            useDataProtectionKeychain: dataProtection
        )
        try items.write(Data([0x00]), account: "probe", accessible: kSecAttrAccessibleAfterFirstUnlock, verify: true)
        try items.delete("probe")
    }
}
#endif

// MARK: - Crypto

#if canImport(CryptoKit)
final class CryptoKitCryptoProviderTests: XCTestCase {
    private func provider(
        _ keys: InMemoryCryptoKeyStore = InMemoryCryptoKeyStore()
    ) -> CryptoKitCryptoProvider {
        CryptoKitCryptoProvider(keys: keys)
    }

    // MARK: wrap / unwrap

    func testWrapUnwrapRoundTrip() async throws {
        let crypto = provider()
        let plaintext = SecretBytes((0 ..< 32).map { UInt8($0) })
        let wrapped = try await crypto.wrap(plaintext)
        XCTAssertNotEqual(wrapped, plaintext)
        let value11 = try await crypto.unwrap(wrapped)
        XCTAssertEqual(value11, plaintext)
    }

    func testWrappingIsNondeterministicButStillUnwraps() async throws {
        let crypto = provider()
        let plaintext = SecretBytes([1, 2, 3, 4])
        let first = try await crypto.wrap(plaintext)
        let second = try await crypto.wrap(plaintext)
        // A fresh nonce every time, or GCM's key reuse rules are broken.
        XCTAssertNotEqual(first, second)
        let value12 = try await crypto.unwrap(first)
        XCTAssertEqual(value12, plaintext)
        let value13 = try await crypto.unwrap(second)
        XCTAssertEqual(value13, plaintext)
    }

    func testWrapHandlesEmptyAndLargePlaintext() async throws {
        let crypto = provider()
        for size in [0, 1, 16, 1024] {
            let plaintext = SecretBytes(secureRandomBytes(size))
            let wrapped = try await crypto.wrap(plaintext)
            let value14 = try await crypto.unwrap(wrapped)
            XCTAssertEqual(value14, plaintext)
        }
    }

    func testATamperedBlobDoesNotUnwrap() async throws {
        let crypto = provider()
        var wrapped = try await crypto.wrap(SecretBytes([9, 9, 9, 9]))
        wrapped[wrapped.count - 1] ^= 0x01
        do {
            _ = try await crypto.unwrap(wrapped)
            XCTFail("authentication tag ignored")
        } catch {}
    }

    func testAnotherHostsBlobDoesNotUnwrap() async throws {
        let mine = provider()
        let theirs = provider()
        let wrapped = try await theirs.wrap(SecretBytes([7, 7, 7, 7]))
        do {
            _ = try await mine.unwrap(wrapped)
            XCTFail("unwrapped a blob wrapped under a different key")
        } catch {}
    }

    func testGarbageIsRejectedRatherThanDecoded() async throws {
        let crypto = provider()
        do {
            _ = try await crypto.unwrap(Data([0x00, 0x01]))
            XCTFail("accepted a blob that is not a sealed box")
        } catch {}
    }

    func testTheWrappingKeyIsKeptSoAnEarlierBlobStillUnwraps() async throws {
        let keys = InMemoryCryptoKeyStore()
        let wrapped = try await provider(keys).wrap(SecretBytes([5, 5, 5]))
        // A second provider over the same store is the same host after a
        // relaunch; it must still read what the first one wrote.
        let value15 = try await provider(keys).unwrap(wrapped)
        XCTAssertEqual(value15, Data([5, 5, 5]))
    }

    // MARK: key agreement

    /// RFC 7748 §6.1.
    private static let alicePrivate: Data = bytes(
        "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"
    )
    private static let alicePublic: Data = bytes(
        "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"
    )
    private static let bobPrivate: Data = bytes(
        "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"
    )
    private static let bobPublic: Data = bytes(
        "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"
    )
    private static let sharedSecret: Data = bytes(
        "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"
    )

    private static func bytes(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            let end = hex.index(start, offsetBy: 2)
            return UInt8(hex[start ..< end], radix: 16)!
        })
    }

    func testKeyAgreementMatchesTheRFC7748Vector() async throws {
        let keys = InMemoryCryptoKeyStore()
        let ref = "pairing"
        keys.preload(Self.alicePrivate, name: CryptoKitCryptoProvider.agreementKeyName(ref))
        let crypto = provider(keys)

        let shared = try await crypto.keyAgree(key: ref, peerPublic: Self.bobPublic)
        XCTAssertEqual(shared, Self.sharedSecret)
        XCTAssertEqual(try crypto.publicKey(for: ref), Self.alicePublic)
    }

    func testBothSidesReachTheSameSecret() async throws {
        let aliceKeys = InMemoryCryptoKeyStore()
        let bobKeys = InMemoryCryptoKeyStore()
        let ref = "pairing"
        aliceKeys.preload(Self.alicePrivate, name: CryptoKitCryptoProvider.agreementKeyName(ref))
        bobKeys.preload(Self.bobPrivate, name: CryptoKitCryptoProvider.agreementKeyName(ref))

        let fromAlice = try await provider(aliceKeys).keyAgree(key: ref, peerPublic: Self.bobPublic)
        let fromBob = try await provider(bobKeys).keyAgree(key: ref, peerPublic: Self.alicePublic)
        XCTAssertEqual(fromAlice, fromBob)
    }

    func testAGeneratedKeyIsKeptAcrossCalls() async throws {
        let keys = InMemoryCryptoKeyStore()
        let crypto = provider(keys)
        let ref = "fresh"
        let first = try await crypto.keyAgree(key: ref, peerPublic: Self.bobPublic)
        let second = try await crypto.keyAgree(key: ref, peerPublic: Self.bobPublic)
        XCTAssertEqual(first, second)
        // ...and it is not the stub's XOR, nor the peer key itself.
        XCTAssertNotEqual(first, Self.bobPublic)
        let stubbed = try await StubCryptoProvider().keyAgree(key: ref, peerPublic: Self.bobPublic)
        XCTAssertNotEqual(first, stubbed)
    }

    func testDifferentKeyRefsAgreeToDifferentSecrets() async throws {
        let crypto = provider()
        let one = try await crypto.keyAgree(key: "a", peerPublic: Self.bobPublic)
        let two = try await crypto.keyAgree(key: "b", peerPublic: Self.bobPublic)
        XCTAssertNotEqual(one, two)
    }

    func testAPeerKeyOfTheWrongLengthIsRefused() async throws {
        let crypto = provider()
        for length in [0, 16, 31, 33, 64] {
            do {
                _ = try await crypto.keyAgree(
                    key: "pairing",
                    peerPublic: Data(repeating: 0, count: length)
                )
                XCTFail("accepted a \(length)-byte peer key")
            } catch let error as CryptoProviderError {
                XCTAssertEqual(error, .badPeerPublicKey(count: length))
            }
        }
    }

    // MARK: randomness

    func testRandomReturnsTheLengthAsked() {
        let crypto = provider()
        for length in [0, 1, 12, 16, 32, 1024] {
            XCTAssertEqual(crypto.random(length: length).count, length)
        }
    }

    func testRandomIsNotTheCountingStub() {
        // `StubCryptoProvider` returns 0, 1, 2, ... Catching that exact shape
        // is the point: the stub reaching production would make every nonce
        // predictable.
        let crypto = provider()
        let counting = Data((0 ..< 64).map { UInt8($0 % 256) })
        for _ in 0 ..< 32 {
            XCTAssertNotEqual(crypto.random(length: 64), counting)
        }
        XCTAssertEqual(StubCryptoProvider().random(length: 64), counting, "the stub still counts")
    }

    func testRandomIsNotConstantWithinOrBetweenCalls() {
        let crypto = provider()
        var seen: Set<Data> = []
        for _ in 0 ..< 64 {
            let bytes = crypto.random(length: 32)
            XCTAssertGreaterThan(Set(bytes).count, 1, "all bytes identical: \(bytes)")
            XCTAssertFalse(seen.contains(bytes), "repeated 32-byte draw")
            seen.insert(bytes)
        }
        XCTAssertEqual(seen.count, 64)
    }

    func testRandomIsRoughlyUniformOverABigDraw() {
        // Not a statistical test, a smoke alarm: 8 KiB from a CSPRNG touches
        // very nearly every byte value, while anything degenerate will not.
        let draw = provider().random(length: 8192)
        XCTAssertGreaterThan(Set(draw).count, 200)
        let ones = draw.reduce(0) { $0 + $1.nonzeroBitCount }
        let expected = draw.count * 4
        XCTAssertLessThan(abs(ones - expected), expected / 10)
    }

    func testItSatisfiesTheCryptoProviderProtocol() async throws {
        let crypto: any CryptoProvider = provider()
        let wrapped = try await crypto.wrap(SecretBytes([1, 2, 3]))
        let value16 = try await crypto.unwrap(wrapped)
        XCTAssertEqual(value16, Data([1, 2, 3]))
        XCTAssertEqual(crypto.random(length: 8).count, 8)
    }

    // MARK: zeroing

    func testZeroWipesABuffer() {
        var bytes: [UInt8] = [1, 2, 3, 4, 5]
        zero(&bytes)
        XCTAssertEqual(bytes, [0, 0, 0, 0, 0])
    }

    func testASecretBufferCanBeWipedOnceItIsDone() async throws {
        // E10 on the Rust side is `Zeroizing`; a `SecretBytes` is a `Data`,
        // which is copy-on-write, so wiping one wipes that copy and nothing
        // else. That limit is why the engine's own key material never leaves
        // Rust unwrapped, and it is worth keeping written down.
        let crypto = provider()
        var shared = try await crypto.keyAgree(key: "pairing", peerPublic: Self.bobPublic)
        XCTAssertNotEqual(shared, Data(repeating: 0, count: 32))
        let copy = shared
        shared.resetBytes(in: shared.startIndex ..< shared.endIndex)
        XCTAssertEqual(shared, Data(repeating: 0, count: 32))
        XCTAssertNotEqual(copy, shared, "a copy is untouched, which is the whole caveat")
    }
}

#if canImport(Security)
final class KeychainKeyStoreTests: XCTestCase {
    func testHostKeysRoundTripOrTheProcessIsNotEntitled() throws {
        let store = KeychainKeyStore(namespace: "test.\(UUID().uuidString)")
        let name = "wrap.aes256"
        let key: Data
        do {
            key = try store.loadOrCreate(name: name, byteCount: 32)
        } catch let error as KeychainError where error.isEntitlementProblem {
            throw XCTSkip("no keychain access in this test process: \(error)")
        }
        defer { try? store.erase(name: name) }

        XCTAssertEqual(key.count, 32)
        XCTAssertGreaterThan(Set(key).count, 1)
        // Asked twice, the same key: otherwise yesterday's wrapped session is
        // unreadable today.
        XCTAssertEqual(try store.loadOrCreate(name: name, byteCount: 32), key)
    }

    /// An imported key — a server key out of a pairing link — comes back
    /// byte for byte, whether or not this device sealed it under an enclave
    /// key on the way in.
    func testAnImportedKeyRoundTripsThroughWhateverProtectionThisDeviceHas() throws {
        let store = KeychainKeyStore(namespace: "test.\(UUID().uuidString)")
        let name = "x25519.server.10155555"
        let imported = Data((0 ..< 32).map { UInt8(0x20 &+ $0) })
        do {
            try store.importKey(imported, name: name)
        } catch let error as KeychainError where error.isEntitlementProblem {
            throw XCTSkip("no keychain access in this test process: \(error)")
        }
        defer { try? store.erase(name: name) }

        XCTAssertTrue(store.contains(name: name))
        XCTAssertEqual(try store.loadOrCreate(name: name, byteCount: 32), imported)
        // And it is reported honestly: either the enclave sealed it or the
        // keychain alone is holding it. Both are device-bound; neither claims
        // the X25519 key itself is inside an enclave.
        XCTAssertTrue([.secureEnclaveSealed, .dataProtectionKeychain].contains(store.protection))
        XCTAssertTrue(store.protection.isDeviceBound)

        try store.erase(name: name)
        XCTAssertFalse(store.contains(name: name))
    }

    /// With the enclave turned off the store must still work and must say so,
    /// rather than reporting protection it did not get.
    func testWithoutTheEnclaveTheStoreSaysSoRatherThanOverclaiming() throws {
        let store = KeychainKeyStore(
            namespace: "test.\(UUID().uuidString)",
            useSecureEnclave: false
        )
        XCTAssertEqual(store.protection, .dataProtectionKeychain)
        let name = "x25519.phone"
        let key: Data
        do {
            key = try store.loadOrCreate(name: name, byteCount: 32)
        } catch let error as KeychainError where error.isEntitlementProblem {
            throw XCTSkip("no keychain access in this test process: \(error)")
        }
        defer { try? store.erase(name: name) }
        XCTAssertEqual(try store.loadOrCreate(name: name, byteCount: 32), key)
    }
}
#endif
#endif

// MARK: - Not covered here, and why
//
// - Connect, read, write, subscribe and the notification path through
//   `CoreBluetoothTransport` need a peripheral. `CBCentralManager` has no
//   injection seam and the delegate callbacks are only ever made by
//   CoreBluetooth itself, so there is nothing honest to assert in process.
//   What is testable without one — the UUID widening and the error mapping,
//   including the rule that no error ever becomes a retry — is above.
// - Bonding end to end needs a pump and a person. The system pairing sheet is
//   drawn by the OS, an app cannot raise or dismiss it, and no simulator
//   produces one, so "the dialog appeared", "the user typed the code on the
//   pump", "the user cancelled" and "a second connection did not ask again"
//   are device tests. What they would drive, though, is the state machine in
//   `BondingMonitorTests` and the classification in
//   `PairingClassificationTests`, both of which run here: the events are
//   exactly the CoreBluetooth callbacks, so the only untested step is the
//   wire delivering them.
// - The accessibility of a keychain item cannot be read back on macOS, so
//   `KeychainStoreKeyTests` pins the attribute the store passes rather than
//   the attribute the keychain stored.

# PumpHostKit

A generic, driver-agnostic host for the sans-IO pump drivers in
[open-source-aid](https://github.com/open-source-aid), plus `YpsoKit`, the
one piece of Ypso-specific host policy that is left once the driver declares
itself.

Local to this checkout, not wired into `Trio.xcodeproj`.

## Why it is generic

`pump-shared` already draws the line in the right place: the driver is a state
machine that does no I/O. It asks for work — connect, write, store, wrap, get
me randomness — and the host does it. Nothing in that contract is specific to
a pump, so nothing in `Sources/PumpHostKit` is either.

```
OsaidBindings    the generated UniFFI surface: the model, the registry, the engine
PumpEngine       the seam: EngineHandle is one conformer, ScriptedEngine the other
PumpHost         the loop: drain actions, dispatch, feed completions back
HostServices     BleTransport / SecureStore / CryptoProvider / HostClock
Session          importing a pairing produced elsewhere: validate, store, confirm
Crypto           Argon2id, BLAKE2b and XChaCha20 — the two CryptoKit lacks
Platform         CoreBluetooth, keychain and CryptoKit behind those protocols
Harness          virtual clock, in-memory store, fault injection, ScriptedEngine
```

`PumpHost` is both halves of the job. Give it CoreBluetooth and it is the
runtime under a LoopKit `PumpManager`. Give it `HostServices.inProcess(...)`
and it is a test rig on virtual time. Same loop, which is the point — the
thing under test is the thing that ships.

## The generated types are the model

There is no Swift re-declaration of the driver contract in this package.
`Action`, `Completion`, `BleOp`, `BleResult`, `Command`, `CommandKind`,
`Event`, `Outcome`, `Slot`, `Class`, `DriverInfo`, `Limits`, `Bounds*`,
`HistoryEntry` and the rest come from `OsaidBindings`, which is
`uniffi-bindgen`'s output over the
[`bindings`](https://github.com/open-source-aid/bindings) crate. PumpHostKit
re-exports it, so `import PumpHostKit` is enough.

`Sources/PumpHostKit/Model/` is down to two files, and neither is a model:

- `Contract.swift` — lookups and redaction over the generated types
  (`DriverInfo.gattEntry`, `Action.transcriptLine`, `Uuid` as text).
- `Units.swift` — the three pieces of arithmetic guideline 13 puts on the
  *adapter*: exact `Decimal` conversion, resolving a percent temp basal
  against the active profile, and comparing the pump's clock to ours.
  Rounding to the device grid is **not** here: that is `boundsInsulinFloor`
  and friends, in Rust, so Swift and Kotlin cannot round differently.

`YpsoKit` is no longer a descriptor. The GATT table, slots, commands,
variants and features all come from `driverById(id: "ypso")`. What is left is
`resendableCharacteristicNames` — which reads the *host* considers safe to
repeat after a timeout — and even that names characteristics rather than
copying their UUIDs, so it is resolved against the driver's own table.

The hand-copy it replaced had drifted: it announced 24 characteristics where
`pump-ypso` declares 19.

## Importing a pairing

`pump-ypso` cannot pair a pump. `Command::Pair` is refused as `Unsupported`
and the only route to `Paired` is a session blob produced elsewhere — today,
by Rockit. `Sources/PumpHostKit/Session/` is the intake for one:

```
SessionImport        validate → wrap → store `Slot::Session` → confirm Paired
SessionBlobValidator the driver's own parser, not a second one
TrioSessionLink      trio://pump-session?v=1&d=<base64url>, read defensively
SessionLinkIntake    one link, once
SessionFileIntake    the bytes half of a document picker
```

Five things it does, in this order, and the order is the point:

1. **Validate before storing.** `SessionBlobValidator` is
   `pump_ypso::inspect_session` across the ABI — magic, length, CRC-32 and the
   version byte, checked by the same parser the engine loads through.
   PumpHostKit does not parse a session blob anywhere, and neither does
   `YpsoKit`: a second parser for a secret format is exactly the drift this
   package has been removing.
2. **Say why.** `SessionImportError` has one case per reason a user interface
   can act on: not a session, truncated, corrupt, a version this build does
   not read, malformed, or a pairing for a different pump than the one the
   user picked.
3. **Write one slot.** `Slot::Session`, wrapped by the host's own keystore,
   under the class the driver declared. `.counters` and `.nonceState` are
   deliberately *not* cleared: they are what stops a nonce being reused under
   a key that is still live, and the driver already ignores a record that
   belongs to a different key.
4. **Confirm.** A fresh engine is built and driven until it settles. Anything
   but `Paired` erases the slot again.
5. **Say nothing else.** No case of any error type here carries a byte of the
   blob, or an underlying store error that might. `ImportedSession` carries
   the serial, the address, the version and the credential *codes* — never the
   32-byte session key and never the authorisation password.

### What a URL costs

A `trio://` link has already passed through the operating system before this
code sees it: device logs, the pasteboard, browser history, possibly a
third-party keyboard. None of that can be taken back. What can be done is
done: `SessionLinkIntake` consumes a link once — a replayed link is refused,
whether it comes from a log or from history — and `ImportedSession.exposure`
is the API saying, in words a view can show, that a user who thinks the link
leaked should pair the pump again.

The wire format is behind `SessionTransferFormat` because it is still being
settled with Rockit. `TrioSessionLink` is one implementation: exactly two
query parameters, a strict unpadded base64url decoder of its own (Foundation's
is lenient in ways that let two links mean one blob), a size cap applied
before decoding, and an unknown parameter refused rather than ignored.

### What Trio still has to add

Nothing in this package is a view. The app needs:

- a screen that takes a pairing and shows `ImportedSession` and
  `SessionImportError`, including the re-pair warning for a link;
- `onOpenURL` wired to one `SessionLinkIntake` — `APP_URL_SCHEME` is already
  `Trio` and `CFBundleURLTypes` is already in `Info.plist`, so there is no
  registration to add;
- a `fileImporter` for `SessionFileType.typeIdentifier`, and that type
  declared in `Info.plist` conforming to `public.data` with the
  `.trio-session` extension.

And, for offline pairing:

- **`pendora` registered in `CFBundleURLTypes`.** It is somebody else's scheme
  and Trio does not declare it today. Without it the operating system never
  hands the link over.
- **`onOpenURL` routed by scheme**: `trio://pump-session` to the
  `SessionLinkIntake`, `pendora://session` to the `ServerKeyLinkIntake`. Give
  them the same `OneShotLinks`.
- **The pump serial, before the link is opened.** `ServerKeyImport.import`
  requires it: a link may carry keys for several pumps and this code will not
  guess which one the user meant. So the screen is "find your pump, then open
  the link", in that order.
- **A screen for `ImportedServerKey`** — the slot, the `fingerprint` to compare
  against what Pendora shows, `protection.description` so the user is told what
  is actually holding the key, and the same re-pair warning `exposure` carries
  for a session link.
- **Then `Command::Pair`**, with `ImportedServerKey.keyRef` as `server_key`.
  Importing the key is not pairing; it is the step before it.

## Offline pairing: the host's half

`Command::Pair { address, server_key }` needs two keys that only the host can
produce or hold, and neither of them crosses the ABI as bytes.

### The phone's own X25519 keypair

`CryptoProvider.publicKey(for:)` is the whole of it: a `KeyRef` in, 32 bytes
out, generated on first use and stable for the life of the install, and the
same private half `keyAgree` uses. There is no accessor for the private half
anywhere in this package — `CryptoKeyStore` can create a key, replace a key
and delete a key, and the only thing that reads one is
`CryptoKitCryptoProvider`, in the file that does the agreement.

`pump-shared` is adding the action that asks for this in API version 2. The
host side is in place; `PumpHost` will dispatch to it as soon as the generated
`Action` carries the case.

**What actually protects that private key, precisely.** The Secure Enclave
holds NIST P-256 keys and nothing else — there is no Curve25519 in it, at any
iOS version, through any API. An X25519 private key therefore cannot live in
the Secure Enclave, and this package does not claim it does. What it does:

- **Always**, a data-protection keychain item:
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `synchronizable = false`.
  Encrypted under the device UID and the passcode, unreadable before the first
  unlock after a boot, never in an iCloud or iTunes backup, never restored onto
  another handset, gone when the app is deleted. `AfterFirstUnlock` rather than
  `WhenUnlocked` is the one trade this host makes, and it is a safety one: the
  engine runs with the phone locked in a pocket.
- **Where the platform gives one**, a Secure Enclave seal *over the bytes in
  that item*. The item holds an AES-256-GCM box whose key comes from an ECDH
  between a P-256 key inside the enclave — created with `.privateKeyUsage` and
  the same accessibility, non-extractable by construction — and a fresh
  ephemeral public key stored beside the box. A keychain item lifted off the
  device is then useless; the enclave key cannot leave the enclave.
- **No biometry.** `.userPresence` would mean a Face ID prompt per key
  agreement, and the engine agrees keys in the background with the phone
  locked. A locked phone must not be a stopped pump.

`HostKeyProtection` is the API saying which of those two happened, and its
`description` is written to be shown to a user. It reports; it never requests,
and no case overstates what it got. Nothing protects the key against code
running inside this app while the device is unlocked: the 32 bytes have to be
in this process to do an X25519 agreement, and no hardware changes that.

### Importing the server key

The exchange is sealed under a *server* key that the driver names as a
`KeyRef` and cannot produce. The only public source for one is a link from
[`nightscout/ypso-pandora`](https://github.com/nightscout/ypso-pandora):

```
pendora://session?d=<base64url(bundle)>&k=<base64url(password)>
```

`Sources/PumpHostKit/Session/ServerKeyImport.swift` reads one:

```
PendoraSessionLink     the two parameters, decoded, bounded, once each
NativeSealedBundleOpener  Argon2id then XChaCha20-Poly1305, behind a protocol
ServerKeyImport        take the key and the slot, file it under a KeyRef
ServerKeyLinkIntake    one link, once — over the same OneShotLinks
```

`k` **is the password**, so the whole link is a secret of the same weight as
the key it protects. Three rules follow:

1. **One answer.** A wrong password, a flipped bit, a KDF this build will not
   run, a version it does not read, a duplicated `d` or `k`, an oversize link,
   bad base64 and bad hex all give `ServerKeyImportError.linkRefused` with one
   fixed sentence. A parser that says *why* decryption failed is an oracle, and
   what it is an oracle for is command of an insulin pump. `noKeyForThisPump`
   is the one refusal with words of its own — it is about the pump, not the
   link, and it quotes nothing out of the bundle.
2. **Nothing kept.** No error carries a byte of the link, the bundle, the
   plaintext or the key. The raw link is never persisted. Every buffer this
   code owns is zeroed; the honest limit is that `JSONSerialization` hands back
   immutable `String`s that Swift gives no way to wipe — the same caveat as
   `SecretBytes` being a `Data`.
3. **Once.** A link is burned the moment it is recognised as ours, before it is
   decrypted and whether or not the import succeeds. `OneShotLinks` is shared
   with `SessionLinkIntake`, so one door covers both kinds of link.

The bundle also carries a session key, the pump's public key, counters and a
phone identity. They are read past and dropped: importing a session is
`SessionImport`'s job and a different format.

### Why the crypto is in this package

Pendora seals its bundle with **Argon2id** and **XChaCha20-Poly1305**. CryptoKit
has neither. Three ways out, and this package took the third:

- *A Swift package for them.* A new third-party crypto dependency in an
  insulin-pump app is a supply-chain decision with no ceiling — it is in every
  future build, under someone else's release process, for one import screen.
- *In Rust, through `bindings`.* Guideline 13 says the bindings must not add
  logic, and a link parser plus a vault reader is logic. Guideline 07 puts
  crypto primitives on the *host* in the first place.
- *Written out here.* `Sources/PumpHostKit/Crypto/` is BLAKE2b, Argon2id and
  HChaCha20 — about 600 lines, no dependency, and held down by published
  vectors: RFC 7693 for BLAKE2b, **RFC 9106 §5.3 for Argon2id** (four lanes,
  three passes, both addressing modes), and draft-irtf-cfrg-xchacha for
  HChaCha20.

The AEAD itself is *not* hand-written: XChaCha20-Poly1305 is IETF
ChaCha20-Poly1305 under a subkey, so the stream cipher, the Poly1305 tag and
its constant-time comparison are Apple's `ChaChaPoly`, and the only cipher code
here is one keyless permutation over a public nonce.

The failure mode is the reassuring part. A KDF that is wrong does not leak a
key — it derives the wrong one, the Poly1305 tag fails, and the import is
refused with nothing stored. Both primitives fail closed.

`SealedBundleOpener` is a protocol regardless, so if the group later wants this
in Rust the import path does not change shape — only which conformer is passed
in.

## What the host enforces

These are driver bugs that would otherwise reach a real pump, so they are
refused before the radio sees them, not logged:

- **Unannounced characteristic.** Any read, write or subscribe outside the
  driver's own `DriverInfo.gatt`.
- **Undeclared subscription.** A subscribe to a characteristic declared
  without `notify` (rule E9).
- **Unannounced slot.** Any store or load outside the slots it declared.
- **Unsupported command.** A build with `delivery` off cannot be handed a
  bolus; the cancels stay, because stopping must work when starting does not.
- **Resend after timeout.** A write that timed out, repeated byte for byte.
  The pump may have acted on the first copy. Read-only characteristics are
  exempt — `YpsoDriver.resendableCharacteristicNames` lists them.
- **Never settled.** An engine still asking for work past the step budget.

And one rule that lives in the outcome rather than in a check: an interrupted
command that *delivers insulin* ends `.unknown`, never `.failed`. A caller is
free to retry a failure. It must never retry a bolus that may have landed.

## Building it

The bindings are not in git — they are 110 MB of static library. Build them
from a sibling checkout of
[`bindings`](https://github.com/open-source-aid/bindings) and drop them in:

```sh
cd ~/Documents/open-source-aid/bindings

# 1. The static libraries. The device and simulator slices are what CI builds;
#    the macOS one is extra, and it is what lets `swift test` run the real
#    engine on the developer's machine.
cargo build --release --features delivery --target aarch64-apple-ios
cargo build --release --features delivery --target aarch64-apple-ios-sim
cargo build --release --features delivery --target aarch64-apple-darwin

# 2. The Swift.
cargo run --bin uniffi-bindgen -- generate \
  --library target/aarch64-apple-ios/release/libosaid_bindings.a \
  --language swift --out-dir generated

# 3. The xcframework, exactly as .github/workflows/ci.yml assembles it, plus
#    the macOS slice.
mkdir -p headers
cp generated/osaidFFI.h headers/
cp generated/osaidFFI.modulemap headers/module.modulemap
rm -rf OsaidBindings.xcframework
xcodebuild -create-xcframework \
  -library target/aarch64-apple-ios/release/libosaid_bindings.a -headers headers \
  -library target/aarch64-apple-ios-sim/release/libosaid_bindings.a -headers headers \
  -library target/aarch64-apple-darwin/release/libosaid_bindings.a -headers headers \
  -output OsaidBindings.xcframework

# 4. Into this package.
cd /Users/baptiste/Documents/Trio/PumpHostKit
rm -rf Vendor/OsaidBindings.xcframework
cp -R ~/Documents/open-source-aid/bindings/OsaidBindings.xcframework Vendor/
cp ~/Documents/open-source-aid/bindings/generated/osaid.swift Sources/OsaidBindings/
```

`Package.swift` picks both up: a `binaryTarget` at
`Vendor/OsaidBindings.xcframework`, and `osaid.swift` as the only source of
the `OsaidBindings` target. Both are gitignored.

The xcframework lives **inside** the package rather than being referenced
across to the sibling checkout, because SwiftPM refuses a `binaryTarget` path
that escapes the package root. That is the only reason; nothing else about the
wiring is a vendoring decision. A CI job that produces the artifact can drop
it at the same two paths and nothing here changes.

### Which Cargo features

`--features delivery` on top of the default `driver-ypso`. Without it the
driver's `commands` list has no bolus, temp basal, extended bolus or
`setBasalProfile`, and the host refuses them — which is a valid build, and the
test for that refusal checks the feature and the command set agree rather than
assuming either.

`sim` is still **off**. It is no longer needed to reach `Paired` — a host
seeds `Slot::Session` itself, and `SessionImportTests` proves it — so the only
thing it would add is a device for a paired engine to talk to. That is worth
turning on the day the host loop is driven through a real exchange; until
then it links simulator code and fixed test keys into a build that has no use
for them.

The bindings must be built from a checkout that carries
`pump_ypso::inspect_session`. That function is a `pump-ypso` change which has
not been pushed, so `bindings/Cargo.toml` currently patches the dependency to
the sibling checkout. See the note in that file.

## Running it

```sh
swift build
swift test          # 136 tests, 7 skipped, no hardware
xcodebuild -scheme PumpHostKit -destination 'generic/platform=iOS' build CODE_SIGNING_ALLOWED=NO
```

The seven skips are all the data-protection keychain: it needs an entitlement
a `swift test` binary does not have, which is also why the Secure Enclave path
in `KeychainKeyStore` is only exercised on device. `PUMPHOSTKIT_FILE_KEYCHAIN_TESTS=1 swift
test` runs the same round trip against the macOS file keychain instead.

### How far the real engine is driven

A real `EngineHandle`, through the real `PumpHost` loop, now reaches
`Paired`: `SessionImportTests` writes a session to `Slot::Session` and a
freshly created engine loads it, unwraps it and comes up paired, with no host
invariant tripped. `EngineHandleTests` still covers the other half — no
session, settles at `Unpaired`.

That took no Rust change to the engine. The engine's route to `Paired` is
`Load(Slot::Session)` followed by `Unwrap`, and both the store and the
keystore are the host's, so a host that is handed a pairing can seed it
itself. What it must not do is *parse* the blob itself — see below.

Everything past pairing that needs a device to answer — fault handling,
timeouts, the `Unknown` rule — is still tested against `ScriptedEngine`,
which is why `PumpEngine` is a protocol.

## Where this sits in the org's architecture

Guideline 13 splits the app side in three. This package is the middle one:

| Piece | Written | Status |
|---|---|---|
| **Bindings** (Rust + generated Swift/Kotlin) | once for all drivers | [`bindings`](https://github.com/open-source-aid/bindings), consumed here |
| **Host runtime** (Swift) | once per platform | **this package** |
| **App adapter** (Trio) | once per app | not started |

**Q7 of guideline 14 is still open**: "who maintains the Kotlin and Swift host
runtimes, and do they live in open-source-aid or in each app?" Putting this in
the Trio checkout answers that question one way. If the group wants the Swift
runtime in `open-source-aid`, this package moves there as is — nothing in it
is Trio-specific, and it depends on `bindings` the way any consumer would.

## Checked against the guidelines

Implemented from [04](https://github.com/open-source-aid/guidelines):

- **E1** — one action outstanding at a time. A completion quoting the wrong id
  is refused by the engine and becomes a host violation, not a shrug.
- **E8** — anything in flight after a link loss that may have reached the pump
  finishes `Unknown`, never `Failed`.
- **E9** — subscriptions only to characteristics declared *with* `notify`.
  `pump-ypso` declares every entry with `notify: nil` — its engine polls bolus
  status rather than listening — so the host refuses any subscription. That is
  now asserted against the driver's own table rather than against a copy of it.
- **E10** — secrets are redacted in the transcript, and the engine's key
  material is zeroised on the Rust side. Note the limit on the Swift side: a
  `SecretBytes` is a `Data`, which is copy-on-write, so wiping one wipes that
  copy and nothing else.
- **Refused vs Unknown** — `Refusal` means nothing was sent, so it is safe to
  change and resubmit; `Unknown` must never be retried automatically.
- **Driver declares everything** — the GATT table and slot list are a boundary
  the host enforces, and they are read from the driver, not from this package.
- **Trio adapter rules** from 13: exact `Decimal(mU) / 1000`, never via
  `Double`; `boundsInsulinFloor` before submitting; temp basals resolved to
  absolute against the active profile.
- **One serial executor per engine** — `PumpHost` is an actor and owns the
  engine; `PumpEngine: Sendable` records that ownership rule. The mutex inside
  `EngineHandle` is a seat belt, not permission.

## What is still missing

1. **A pump on the other end of a paired session.** The engine now reaches
   `Paired` in a Swift test, but everything it then does needs a device to
   answer. `--features sim` on the bindings would give one in process; it is
   still off, and `ScriptedEngine` still carries the post-pairing host tests.
2. **CGM** — gap 1 of the bindings. `cgmDrivers()` is empty and
   `newCgmEngine()` returns `NotImplemented`; nothing here calls either.
3. **Q8 — licensing — is a real blocker for Trio specifically.** The drivers
   are AGPL-3.0-or-later and Q8 flags App Store distribution for iOS as
   unconfirmed. That needs an answer before any of this ships, not after.
4. **Reconnect policy.** Guideline 07 puts reconnect and backoff on the host,
   and Q2 leaves open whether the driver needs to say "keep alive" or
   "reconnect in N ms". `PumpHost` does not reconnect at all yet.
5. **A device pass over `Sources/PumpHostKit/Platform/`.** The crypto and the
   UUID widening are covered by tests; the radio paths — connect, discovery,
   read, write, subscribe, notifications, and the timeout and disconnect
   mapping — have no in-process seam and still need a pump.

   Two things worth knowing before that pass:

   - **CoreBluetooth has no MAC addresses.** `Address` is filled from the
     first six bytes of the per-app peripheral `UUID`, recorded while
     scanning, and `peripheralIdentifiers` persists that map across launches.
     A `.connect` for an address never seen in a scan answers `.failed`.
   - **The transport never retries**, and not retrying is more work than it
     sounds: an operation reported as `.timeout` is still owed an answer by
     CoreBluetooth, so late answers are counted per characteristic and dropped
     rather than handed to the next operation on the same one.
6. **The LoopKit `PumpManager` adapter** — the third piece of guideline 13,
   and the only one that is allowed to know about Trio.

### Rough edges in the generated API

Worth fixing in `bindings` rather than shimming here, and only the first one
is shimmed today:

- `Notification` collides with `Foundation.Notification`, so every Swift file
  that imports both has to qualify it. PumpHostKit exports
  `PumpNotification` as an alias. A `BleNotification` or `DeviceNotification`
  on the Rust side would remove the need.
- `Uuid` and `Address` cross as bare `Data` with no parser or formatter on
  either side, so every host writes its own hex. `Data.uuidString` and
  `Data.uuid(_:)` in `Contract.swift` are that. Exported helpers in the crate
  would mean one implementation instead of one per platform.
- `SecretBytes` is a `Data` typealias, so Swift gets no redacted `description`
  and no distinct type. Anything holding one has to remember not to log it.
- `DriverInfo.slots` is a `[SlotDeclaration]` and `commands` a `[CommandKind]`,
  so a host that wants a lookup writes a linear scan. Not wrong, just a scan
  per check.

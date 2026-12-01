# TrioPumpAdapter

The third piece of guideline 13: a LoopKit `PumpManager` on top of
[`PumpHostKit`](../PumpHostKit). The bindings are the model, `PumpHostKit` is
the host runtime, and this is the only piece allowed to know about Trio.

Local to this checkout, and **not wired into `Trio.xcodeproj`** — see
[Wiring it into Trio](#wiring-it-into-trio).

```
Units.swift                 Decimal ↔ mU ↔ Double, and Bounds::floor
Outcomes.swift              Outcome → PumpManagerError, refused vs unknown
DeliveryCapability.swift    what this build can do, read from the driver
PumpHostSession.swift       the bridge: LoopKit's protocol → the actor
HistoryMapping.swift        HistoryEntry → NewPumpEvent, identity included
TrioPumpManagerState.swift  rawState, and the onboarding fallbacks
TrioPumpManager.swift       the conformance
  +Commands.swift             LoopKit's calls → Command values
  +Internals.swift            the snapshot, the Task hop, delegate traffic
UIDriver/                   YpsoKitUI's seam, satisfied against the session
  PumpSetupEnvironment.swift  the non-engine half, and the advertisement filter
  LiveYpsoSetupEnvironment…   CoreBluetooth, the keychain, the intakes
  UnlinkedYpsoPump.swift      the seam when no driver is linked
  TrioPumpManager+UIDriver…   the conformance
  TrioPumpManager+UIState…    the snapshot, its stream, the status notice
UI/                         a package of its own: the PumpManagerUI surface
```

## Delivery is off, and the adapter says so

Guideline 13's migration path is explicit: status and history first, behind a
flag, delivery later after a pilot. The bindings implement that as a Cargo
feature. Without `--features delivery` the driver's own `commands` list has no
bolus, no temp basal, no extended bolus and no `setBasalProfile`, and
`PumpHost` refuses them before the engine sees them.

This adapter checks the same list **first**, in `DeliveryCapability`, so a
bolus on a status-only build comes back as

```
PumpManagerError.configuration(TrioPumpAdapterError.notBuilt(.bolus))
```

— a sentence a screen can show — rather than as a thrown host `Violation`, and
above all rather than as a silent success Trio would log as insulin the body
never received. `DeliveryCapability` reads `DriverInfo.commands`; there is no
constant in this package that says what a pump can do.

The stop paths are checked separately and are expected to survive a
`delivery`-off build: `suspend` and `cancelTempBasal` stay, because stopping
must work when starting does not. `SafetyTests` asserts both halves.

## An unpaired pump is a state, not an error

`pump-ypso` cannot pair a pump. `Command::Pair` is refused as `Unsupported`
and the only route to `Paired` is a session blob produced elsewhere and
written to `Slot::Session` — see `pump-ypso/.docs/pairing.md` and
`PumpHostKit/Sources/PumpHostKit/Session/`. A fresh install therefore lives,
permanently, in a state where nothing can be commanded, and that is not a
fault to retry.

So `PumpPairingState` is a first-class value on the manager, `isOnboarded` is
false until there is a session, and every command answers
`TrioPumpAdapterError.notPaired` with a recovery suggestion that says to import
a pairing. Nothing in this package fabricates a session, and nothing parses a
session blob.

The import screen itself is Trio's, and `PumpHostKit`'s README lists what it
needs. This adapter does not include one.

## Bridging LoopKit's protocol to the actor

`PumpHost` is an actor, and the engine underneath it must be driven from one
serial executor for its whole life (guideline 04, rule E1; `EngineHandle`'s
internal mutex is a seat belt, not permission). LoopKit asks for the opposite:
properties read synchronously from any thread, and methods that take a
completion handler and must not block their caller.

`PumpHostSession` is the bridge, and it is three separate guarantees:

1. **One executor.** The engine is reached only through `PumpHost`, which is an
   actor, so every call already arrives on that one executor.
2. **One command at a time, in order.** Actor isolation alone does *not* give
   this. `PumpHost.submit` suspends while it drains actions, and Swift actors
   are reentrant, so a second `submit` would interleave with the first across
   that suspension. `PumpHostSession` holds an async FIFO gate — a
   continuation queue, not a lock — that makes one command's
   submit-run-settle sequence atomic with respect to every other command. No
   thread is ever blocked.
3. **Nothing synchronous touches the engine.** Each `PumpManager` method hands
   a job to the session inside a `Task` and returns immediately; the
   completion handler is called later, on `delegateQueue`. Everything LoopKit
   reads synchronously — `status`, `lastSync`, `supportedBolusVolumes`,
   `rawState` — comes from a lock-guarded snapshot in `TrioPumpManager`, which
   is updated *from* the session and never read *through* it.

Commands flow in asynchronously; state flows out as a snapshot. The two never
swap roles.

One path deliberately bypasses the gate: `emergencyStop()`. `Engine::stop()`
is never refused and never queued behind anything else (rule E4), and a stop
that waited for the bolus it was cancelling would be useless. `cancelBolus` is
that path — `pump-shared` has no `CancelBolus` command.

LoopKit's completion handlers are not `@Sendable`; the protocol predates strict
concurrency. `UncheckedSendable` in `+Internals.swift` is the single, named
place that crossing is admitted, and `@preconcurrency import LoopKit` is what
keeps the rest of the module in Swift 6 language mode.

## The rules from the mapping tables

| Rule | Where |
|---|---|
| `Decimal(mU) / 1000`, never via `Double` | `TrioInsulin`, over `PumpHostKit.InsulinUnits` |
| A `Double` from LoopKit is parsed, not reinterpreted | `TrioInsulin.decimalUnits(fromLoopKit:)` |
| `Bounds::floor` before `submit`, never `nearest` | `DeviceGrid` → `boundsInsulinFloor` and friends, in Rust |
| Temp basals stored absolute; percent resolved against the profile | `TempBasalResolution` |
| Durations are whole minutes | `DeviceGrid.duration(flooringSeconds:in:)` |
| `enactTempBasal` with duration 0 → `CancelTempBasal` | `+Commands.swift` |
| `Outcome.unknown` → `uncertainDelivery`, never retried | `CommandResult`, `TrioPumpManager.record(_:)` |
| `Outcome.refused` → nothing was sent, safe to resubmit | `CommandResult.isSafeToResubmit` |
| `syncIdentifier` from `historySyncId(serial:sequence:)` | `HistoryMapping` |
| Battery `percent / 100`, reservoir on each status | `apply(pumpStatus:)` |
| Alarms → `PumpAlarmType` | `HistoryMapping.alarmType(_:)` |
| Extended bolus not exposed | no `extendedBolus` path; the *history* record still becomes a dose |

### Two conversions, and where each one happens

Trio's side is `Decimal` and LoopKit's side is `Double`, so a `Double` has to
appear somewhere. The rule is *where*: a `Double` from LoopKit becomes a
`Decimal` before any arithmetic, and a `Decimal` becomes a `Double` only at
LoopKit's own boundary, after all of it. No intermediate value is a `Double`.

`TrioInsulin.decimalUnits(fromLoopKit:)` parses the `Double`'s shortest
round-tripping description rather than calling `Decimal(_: Double)`, because
the binary value of `2.37` is `2.36999999999999988…` and the user asked for
2.37. `UnitConversionTests` pins that, and pins that 2.37 U floors to 2.35 U on
a 0.05 U grid and never above the request.

### Rounding down twice

Units to whole milliunits with `NSDecimalRound(.down)`, then milliunits to the
device grid with `Bounds::floor` — which is in Rust, so Swift and Kotlin cannot
round differently. A request above the pump's ceiling is floored *down* to the
ceiling, which is still under the request; a request below the pump's smallest
supported value is refused rather than rounded up to it.

### Refused and unknown

The one pair that must never be swapped:

* **`refused`** — nothing was sent. The caller may change the request and
  submit it again. `CommandResult.isSafeToResubmit` is true.
* **`unknown`** — something was sent and the result is not known. It becomes
  `PumpManagerError.uncertainDelivery` *and* `status.deliveryIsUncertain`,
  it is persisted in `rawState` so it survives a relaunch, and it is **never
  retried** — not by this adapter, not after a reconnect, not ever
  automatically. It is cleared only by a status read in which the engine itself
  says delivery is no longer uncertain.

`PumpHostSession` applies the same reading to a host `Violation` thrown out of
`submit`: `unsupportedCommand` is thrown before the engine is handed anything,
so nothing was sent; every other violation is thrown mid-flight, so a
delivering command becomes `unknown`. An engine that settles without finishing
a delivering command is `unknown` too.

## Running it

LoopKit's `Package.swift` declares `platforms: [.iOS("15.0")]` and no macOS
platform, so SwiftPM builds it for macOS 12 and its HealthKit use does not
compile. Raising that would mean editing `LoopKit/Package.swift`, which this
package does not own, so the deployment target is overridden on the command
line instead:

```sh
swift build --build-system native -Xswiftc -target -Xswiftc arm64-apple-macos14.0
swift test  --build-system native -Xswiftc -target -Xswiftc arm64-apple-macos14.0   # 61 tests, no hardware
xcodebuild -scheme TrioPumpAdapter -destination 'generic/platform=iOS' build CODE_SIGNING_ALLOWED=NO

# The PumpManagerUI half, which is iOS-only. See "The UI, and the Mac" below.
cd UI && xcodebuild -scheme TrioPumpAdapterUI -destination 'generic/platform=iOS' \
    build CODE_SIGNING_ALLOWED=NO
```

A plain `swift build` fails, and it fails inside LoopKit rather than here. The
`--build-system native` flag is needed because the newer Swift Build backend
ignores the `-Xswiftc -target` override for dependency targets.

The tests run against `ScriptedEngine` and `HostServices.inProcess(...)` from
`PumpHostKit`'s harness: no radio, no pump, no session, virtual time. They
cover unit exactness, percent-to-absolute resolution, `unknown` surfacing as
uncertain delivery and never being retried, `refused` being safe to resubmit,
an unpaired pump, and a delivery command on a build without the feature.

`UIDriverTests` covers the seam: that every member reaches the session or the
environment, that an import refusal arrives unwrapped and renders as its own
sentence, that an advertisement no driver claimed is never offered, that
`unpair()` erases `Slot.session`, and that an unpaired pump and a
`delivery`-off build are both *reported* — `.unpaired` and `.readOnly` — rather
than faked.

## The UI, and the Mac

`YpsoKitUI` holds the screens and defines `YpsoPumpUIDriver`, the one protocol
an adapter has to satisfy to drive them. This package is the conformer that
ships, in `UIDriver/`, and the split inside it is the seam's own:

* `snapshot()`, `snapshotUpdates()` and `unpair()` are about the pump being
  driven, and go through `PumpHostSession` — the single path to the engine.
  `snapshotUpdates()` is fed by the same drained events the status is built
  from, so a screen watching it opens no second subscription.
* scanning, bonding and the two imports happen *before* there is anything to
  drive, and go to `PumpSetupEnvironment`. `LiveYpsoSetupEnvironment` is the
  one that ships; it takes the app's `SessionTransferFormat` and the app's
  `OneShotLinks`, because a link parser belongs in the driver and there must
  be exactly one burn list behind every path a link can arrive on.

Two rules the conformance keeps, and is tested on:

* `discoveredPumps()` yields only advertisements `matchAdvertisement` claimed.
  The UI does no matching, and `DiscoveredPumpFilter` is the one place the
  question is asked.
* `importSession` and `importServerKey` throw `SessionImportError` and
  `ServerKeyImportError` **unwrapped**. The screens render those errors' own
  descriptions and nothing else, and the uniformity of those descriptions is a
  security property.

### `PumpManagerUI` is a package of its own

`UI/` is a separate SwiftPM package, declared for iOS only, holding one file.
`PumpManagerUI` lives in `LoopKitUI`, and `LoopKitUI` cannot be built for
macOS: it carries an iOS-only xib, and its `SwiftCharts` dependency imports
`UIKit`.

A target inside *this* package does not escape that, even with
`.product(…, condition: .when(platforms: [.iOS]))`: `swift build` builds every
target of the root package and the conditioned product is built with them,
which was measured rather than assumed. The first casualty would be
`swift build` and `swift test` on a developer machine — where all 61 of this
package's tests run, without Xcode and without hardware.

So the app links two products: `TrioPumpAdapter` for the `PumpManager` and
`TrioPumpAdapterUI` for the screens. The conformance there is shaped like
`MedtrumKitUICoordinator` and `DanaUICoordinator` — a `UINavigationController`
conforming to `PumpManagerOnboarding` and `CompletionNotifying`, which is what
`PumpConfig.PumpSetupView` drives — with one difference: the screen sequence
already exists in `YpsoKitUI` as a `NavigationStack`, so there is exactly one
`DismissibleHostingController` in it.

Two Swift 6 concessions are made there and nowhere else, both because LoopKitUI
predates strict concurrency and both named in the file: `@preconcurrency` on
the `PumpManagerUI`, `PumpManagerOnboarding` and `CompletionNotifying`
conformances, with `@MainActor` on the three members that build a view
controller. Nothing is `@unchecked`.

The one decision the UI layer does *not* make is what to say about this pump:
`TrioPumpStatusNotice`, in this package, decides between "no pairing imported",
"delivery uncertain" and "read only", and `pumpStatusHighlight` renders it.
That keeps the decision testable on a Mac.

## Wiring it into Trio

Not done here: another agent owns the app tree and `Trio.xcodeproj`, and a
second editor would conflict. The follow-up is:

1. **Add the package.** `File ▸ Add Package Dependencies ▸ Add Local…`,
   pointing at `TrioPumpAdapter`, and link the `TrioPumpAdapter` library into
   the `Trio` target. `PumpHostKit` has to be added the same way first; it is
   not in the project either.
2. **Add `TrioPumpAdapter/UI` as a second local package** and link
   `TrioPumpAdapterUI` into the `Trio` target, beside `TrioPumpAdapter` and
   `YpsoKitUI`. It is iOS-only by design — see "The UI, and the Mac" above.
3. **Register a factory for `LiveYpsoSetupEnvironment`**, built with the app's
   own `SessionTransferFormat` and the app's single `OneShotLinks`:

   ```swift
   TrioPumpManager.registerSetupEnvironmentFactory { namespace in
       TrioPumpSetupEnvironmentFactory.live(namespace: namespace, oneShotLinks: intake.oneShotLinks)
   }
   ```

   A factory, and not an assignment, because the manager that runs setup is
   one Trio has never seen: `TrioPumpUICoordinator` builds it with
   `TrioPumpManager(rawState: [:])` and hands it over only *after* a pairing
   has been imported, so the injection in `pumpManager.didSet` is far too late
   to reach the manager doing the scan, the bonding and the import. Every
   manager asks the factory for its own on the way up.

   The `namespace` the factory is handed is that manager's own
   `storageNamespace`: the keychain namespace its session, host key, counters
   and server keys live under. The environment's `KeychainStore` and
   `CryptoKitCryptoProvider` **must** be built with exactly that string, or the
   pairing the setup screens import lands in a store the engine never reads.
   `TrioPumpManager.storageNamespace` is the same value, for the `didSet`
   injection, which is still worth keeping for a restored manager.

   With no factory registered — or one that returns nil, which is how an app
   says no driver is linked into this build — the seam answers through
   `UnconfiguredSetupEnvironment`, whose `driverInfo` is nil and whose scan
   screen therefore says this build cannot talk to this pump — honest, and not
   useful.

   Pass the app's `CryptoKitCryptoProvider` as `crypto:` as well — the same one
   `serverKeyImport` and `protection` were built from. It is optional only so
   that adding it broke no call site, and leaving it out disables pairing:
   without a keystore to ask, `serverKeyPresence(forSerial:)` answers
   `.cannotTell`, and the pairing screen refuses rather than risk agreeing a
   key against a `KeyRef` the keystore would mint on the spot.
4. **Add a `PumpCatalogEntry`** to `DeviceCatalog.pumps`:

   ```swift
   PumpCatalogEntry(
       TrioPumpManager.self,
       manufacturer: /* a new case for the manufacturer */,
       name: "YpsoPump",
       basalCapability: BasalRateCapability(supportedRates: TrioPumpManager.onboardingSupportedBasalRates),
       reportsRewindEvents: true
   )
   ```

   `DeviceCatalog` is a plain `enum` read during `injectServices`, so this is
   the only registration needed; `pumpManagersByIdentifier` picks it up from
   `pluginIdentifier`, which is `"OpenSourceAidPump"`.
5. **Call `start()`** on the manager once `BaseDeviceDataManager` has set
   `pumpManagerDelegate` and `delegateQueue`. Nothing happens before that: the
   host loop is not running and the pairing state stays `.loading`.
6. **A session-import screen**, and the `Info.plist` work for it, as
   `PumpHostKit`'s README sets out. Without one the pump can never leave
   `.unpaired`, which is correct and visible but not useful.
7. **Keep `delivery` off** in the bindings build until the status-and-history
   pilot is done. The adapter is written to be useful in that state; it does
   not need a flag of its own.

## What is real and what is stubbed

**Real**, and tested without hardware: the command mapping and every rounding
rule; the outcome mapping, including the refused/unknown distinction and the
uncertainty latch; status and therapy translation; history translation
including identity, mutability and alarms; the pairing-state and
delivery-capability gates; the serialisation bridge; `rawState` round-tripping;
the dose progress reporter.

**Real but unexercised**, because it needs a pump or an app: `ensureCurrentPumpData`'s
delegate round trip (`hasNewPumpEvents` is only advanced past when Trio says it
stored them — tested as a pure mapping, not end to end), `makeDefaultSession`'s
CoreBluetooth and keychain wiring, and everything behind `Event.deviceInfo`.

**Stubbed, and marked as such in the code**:

* The delivery-uncertainty recovery screen. One placeholder view controller:
  the adapter already refuses to resend after an `Outcome.unknown`, and the
  screen that shows a reconciled picture of what the pump actually did is not
  written.
* The HUD and the pump artwork. `hudProvider` returns nil, which LoopKit
  allows.
* `LiveYpsoSetupEnvironment` itself. Every line of it needs a radio, a
  keychain or a link somebody else produced, so nothing exercises it; what
  *is* tested is everything it delegates to and everything that forwards to
  it.
* `estimatedDuration(toBolus:)` is a constant — 1 U per 30 s — because no field
  in `DriverInfo`, `Limits` or `Capabilities` carries delivery speed.
* `setMustProvideBLEHeartbeat(_:)` is a no-op. The host runs no heartbeat and
  does not reconnect yet; see item 4 of `PumpHostKit`'s "What is still
  missing".
* `acknowledgeAlert` completes immediately: the driver raises alarms as history
  and status, not as LoopKit alerts.

## Mapping-table rules this adapter cannot satisfy yet

1. **The onboarding grids are placeholders.** `onboardingSupportedBolusVolumes`,
   `onboardingSupportedBasalRates` and `onboardingMaximumBasalScheduleEntryCount`
   are asked for before any pump exists, but `Limits` and `Capabilities` arrive
   from the *device*, in `Event.deviceInfo` — `DriverInfo` does not carry them.
   `TrioPumpAdapterDefaults` is a conservative stand-in (0.05 U steps), replaced
   by the device's own `Bounds` as soon as the engine reports them. A
   `DriverInfo`-level declaration of nominal limits would close this; it belongs
   in `bindings`, not here.
2. **`bolusIncrement` from "the first supported bolus volume" is approximated
   by the whole `values()` list.** Trio's table says to use the first tier's
   step with tiered bounds; this adapter exposes `Bounds::values()` as
   `supportedBolusVolumes`, which is what LoopKit actually consumes, and floors
   with `Bounds::floor` rather than with any step of its own. Nothing here reads
   `tiers` directly.
3. **`cancelBolus` cannot report what was delivered.** `pump-shared` has no
   `CancelBolus`, so cancelling is `Engine::stop()`, whose outcome does not
   carry a delivered amount. The adapter returns `nil`, which LoopKit documents
   as "cancelled bolus information is not available"; the real figure arrives
   with the next history sync under the pump's own record identity, where it
   cannot be double-counted.
4. **No dose is synthesised for a bolus the adapter itself commanded.** Identity
   comes from the pump's record, and a synthesised dose would carry an identity
   the deduplication cannot match. Delivery appears in `status.bolusState` from
   `Event.progress` immediately, and as a stored dose at the next history sync.
5. **`Outcome.approximated` is treated as success.** `Approximation.bolus`
   carries what was actually delivered, but reporting it as a dose would
   collide with rule 4 above. It is surfaced in `CommandResult.approximated`
   for a caller that wants it, and the delivered amount reaches Trio through
   history.
6. **`syncClock` / clock drift is not driven.** `PumpClock.drift` exists in
   `PumpHostKit` and the engine takes `handleWallClock`, but nothing here
   decides when to resynchronise a pump's clock, and
   `pumpManager(_:didAdjustPumpClockBy:)` is never called.

## Changes wanted in PumpHostKit

The one that was asked for has landed. `PumpHost.events` used to grow without
bound for the life of the host, and `PumpHostSession` kept a cursor and copied
the whole array on every command — O(n) per command in the number of events
ever produced. `PumpHost.drainEvents()` now returns the buffer and clears it,
draining the engine first, so `takeNewEvents()` is O(what just happened) and
picks up events produced with no command in flight. That is what
`snapshotUpdates()` is fed from.

`PumpHostSession` is the only reader of it, which is a requirement rather than
a coincidence: anything else draining the same host would take events this
session then never sees.

# adapter-trio

The host side of an open-source-aid pump driver, in Swift, and the LoopKit
`PumpManager` that lets Trio drive one.

Two packages:

| | |
|---|---|
| `PumpHostKit` | The runtime every driver needs: the action loop, the CoreBluetooth transport, the keychain, session import, and the generated UniFFI bindings. Knows nothing about any particular pump. |
| `TrioPumpAdapter` | The `PumpManager`: commands, history, dose accounting, grids, persisted state. Knows nothing about any particular pump either — except where noted below. |

## What this is for

A driver in `pump-shared`'s sans-IO shape decides *what* to say to a pump and
never performs any I/O. Something has to hold the radio, the clock and the
keychain, run its action loop, and translate its vocabulary into the one the
app speaks. That is this.

The dependency on LoopKit is deliberate. It is the vocabulary Trio and the
adapter share — doses, pump events, delivery state — and the seam between a
driver and the app has to be written in *something*. It is Trio's fork of
LoopKit, not the upstream one.

## Not generic yet

Honest about the state it is in rather than claiming otherwise:

- `TrioPumpAdapter/Sources/TrioPumpAdapter/UIDriver/` is the YpsoPump setup
  and settings seam. It belongs in the Ypso kit, not here.
- Three imports in the core name a specific driver rather than receiving one:
  `DeliveryCapability.swift` and `TrioPumpManager.swift` construct
  `YpsoDriver` directly. Until a driver is injected instead, this package is
  generic in shape but not in fact.

## Building

Neither package builds from a standalone checkout today. `Package.swift`
reaches for `../LoopKit` and `../YpsoKitUI` by path, because both packages
have so far lived inside a Trio checkout. Pinning those is the first thing to
do here.

`PumpHostKit/Vendor/OsaidBindings.xcframework` and the generated
`Sources/OsaidBindings/osaid.swift` are build products of the `bindings`
repo and are not committed. See `PumpHostKit/README.md`.

## Tests

81 in `TrioPumpAdapter`, covering dose identity and accounting, history
mapping, pairing refusals and the device grids; 13 more in `PumpHostKit` for
link supervision, plus the host loop, error mapping and session import. They
run with no radio and no pump: the host loop takes its services by injection,
and the suites pass a simulated engine and an in-process transport.

What they cannot cover is anything CoreBluetooth only does with a real peer —
bonding, and whether a cancelled connection produces exactly one disconnect.
`PumpHostKit/Tests/PumpHostKitTests/PlatformServicesTests.swift` lists those
at the bottom, and why.

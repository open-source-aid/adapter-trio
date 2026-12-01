# adapter-trio

The Swift side of an open-source-aid driver, and the adapter that lets Trio
drive one. Pumps today, CGMs next. No driver-specific code: a driver is
chosen by id from the registry the bindings link.

| Target | |
|---|---|
| `OsaidBindings` | The generated UniFFI surface. Built from the `bindings` crate; not in git. |
| `AdapterTrio` | The host runtime (action loop, CoreBluetooth, keychain, session import) and the LoopKit `PumpManager`. |

The `PumpManagerUI` conformance is not here yet: it still reaches into one
driver's screens.

`Package.swift` reaches for `../LoopKit` by path — Trio's fork, which is the
vocabulary Trio and the adapter share. It needs pinning before this builds
from a standalone checkout.

## Tests

176, no radio and no device: the host loop takes its services by injection.
What CoreBluetooth only does with a real peer is listed at the bottom of
`Tests/AdapterTrioTests/PlatformServicesTests.swift`.

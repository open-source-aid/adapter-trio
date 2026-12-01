# adapter-trio

The Swift side of an open-source-aid driver, and the adapters that let Trio
drive one. Pumps today, CGMs next.

| Target | |
|---|---|
| `OsaidBindings` | The generated UniFFI surface. Built from the `bindings` crate; not in git. |
| `PumpHostKit` | The host runtime: action loop, CoreBluetooth transport, link supervision, keychain, session import. No LoopKit, no pump. |
| `YpsoKit` | One driver lookup. |
| `TrioPumpAdapter` | The LoopKit `PumpManager`. |

A CGM adapter is a target beside `TrioPumpAdapter`, on the same host runtime.

## State

- `Sources/TrioPumpAdapter/UIDriver/` is the YpsoPump setup seam and belongs
  in the Ypso kit.
- `DeliveryCapability.swift` and `TrioPumpManager.swift` construct
  `YpsoDriver` rather than receiving a driver.
- `Package.swift` reaches for `../LoopKit` and `../YpsoKitUI` by path. Both
  need pinning before this builds from a standalone checkout.

The LoopKit dependency is deliberate: it is the vocabulary Trio and the
adapter share. It is Trio's fork, not upstream.

## Tests

94, no radio and no device: the host loop takes its services by injection.
What CoreBluetooth only does with a real peer — bonding, and whether a
cancelled connection yields exactly one disconnect — is listed at the bottom
of `Tests/PumpHostKitTests/PlatformServicesTests.swift`.

# adapter-trio

The Swift side of an open-source-aid driver, and the adapter that lets Trio
drive one. Pumps today, CGMs next. `AdapterTrio` carries no driver-specific
code: a driver is chosen by id from the registry the bindings link, and each
driver's own kit is a target beside it.

| Target | |
|---|---|
| `OsaidBindings` | The generated UniFFI surface. Not in git — see below. |
| `AdapterTrio` | The host runtime (action loop, CoreBluetooth, keychain, session import) and the LoopKit `PumpManager`. |
| `YpsoKit` | The YpsoPump: its driver lookup, and its setup and settings screens. One target per driver. |

The `PumpManagerUI` conformance is not here yet: it still reaches into one
driver's screens.

`Package.swift` reaches for `../LoopKit` by path — Trio's fork, which is the
vocabulary Trio and the adapter share. It needs pinning before this builds
from a standalone checkout.

## Tests

176, no radio and no device: the host loop takes its services by injection.
What CoreBluetooth only does with a real peer is listed at the bottom of
`Tests/AdapterTrioTests/PlatformServicesTests.swift`.

## Building the bindings

`Sources/OsaidBindings/osaid.swift` and `Vendor/OsaidBindings.xcframework` are
build artifacts of the [`bindings`](https://github.com/open-source-aid/bindings)
crate. From a checkout of it:

```sh
for t in aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin; do
  cargo build --release --features delivery --target $t
done

cargo run --bin uniffi-bindgen -- generate \
  --library target/aarch64-apple-ios/release/libosaid_bindings.a \
  --language swift --out-dir generated

mkdir -p headers
cp generated/osaidFFI.h headers/
cp generated/osaidFFI.modulemap headers/module.modulemap
rm -rf OsaidBindings.xcframework
xcodebuild -create-xcframework \
  -library target/aarch64-apple-ios/release/libosaid_bindings.a -headers headers \
  -library target/aarch64-apple-ios-sim/release/libosaid_bindings.a -headers headers \
  -library target/aarch64-apple-darwin/release/libosaid_bindings.a -headers headers \
  -output OsaidBindings.xcframework
```

Then, in this checkout:

```sh
cp -R <bindings>/OsaidBindings.xcframework Vendor/
cp <bindings>/generated/osaid.swift Sources/OsaidBindings/
```

The `diag` feature must stay off in anything distributed.

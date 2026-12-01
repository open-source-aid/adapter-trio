// swift-tools-version: 6.0
import PackageDescription

// The `PumpManagerUI` half of the adapter, as a package of its own.
//
// ## Why it is not a target of `TrioPumpAdapter`
//
// `PumpManagerUI` lives in `LoopKitUI`, and `LoopKitUI` cannot be built for
// macOS: it carries `TextFieldTableViewCell.xib`, which `ibtool` refuses for a
// Mac target, and its `SwiftCharts` dependency imports `UIKit`, which simply
// does not exist there.
//
// A target inside `TrioPumpAdapter` does not escape that, even behind
// `.product(…, condition: .when(platforms: [.iOS]))`: `swift build` builds
// every target of the root package, and the conditioned product is built with
// them. The first thing that would break is `swift build` and `swift test` on
// a developer machine — the thing `ScriptedEngine` and `HostServices.inProcess`
// exist to make possible, and the thing 27 of this adapter's tests run on.
//
// So this is a separate package, declared for iOS only. `swift build` in
// `TrioPumpAdapter` never sees it; Xcode builds it for the app, where
// `LoopKitUI` is a first-class citizen:
//
//     xcodebuild -scheme TrioPumpAdapterUI -destination 'generic/platform=iOS' \
//         build CODE_SIGNING_ALLOWED=NO
//
// The app links *both* products: `TrioPumpAdapter` for the `PumpManager` and
// `TrioPumpAdapterUI` for the screens.
let package = Package(
    name: "TrioPumpAdapterUI",
    defaultLocalization: "en",
    platforms: [.iOS("17.6")],
    products: [
        .library(name: "TrioPumpAdapterUI", targets: ["TrioPumpAdapterUI"])
    ],
    dependencies: [
        .package(path: ".."),
        .package(path: "../../LoopKit"),
        .package(path: "../../YpsoKitUI")
    ],
    targets: [
        .target(
            name: "TrioPumpAdapterUI",
            dependencies: [
                .product(name: "TrioPumpAdapter", package: "TrioPumpAdapter"),
                .product(name: "YpsoKitUI", package: "YpsoKitUI"),
                .product(name: "LoopKit", package: "LoopKit"),
                .product(name: "LoopKitUI", package: "LoopKit")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)

// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TrioPumpAdapter",
    defaultLocalization: "en",
    platforms: [.iOS("17.6"), .macOS(.v14)],
    products: [
        .library(name: "TrioPumpAdapter", targets: ["TrioPumpAdapter"])
    ],
    dependencies: [
        // The host runtime. Relative path: this package is local to the Trio
        // checkout and is not published anywhere.
        .package(path: "../PumpHostKit"),
        // LoopKit. The core target is used everywhere; `LoopKitUI` is reached
        // only from `TrioPumpAdapterUI`, and only on iOS — see that target.
        .package(path: "../LoopKit"),
        // The screens. No LoopKit anywhere in them; they are driven through
        // `YpsoPumpUIDriver`, which this package conforms to.
        .package(path: "../YpsoKitUI")
    ],
    targets: [
        .target(
            name: "TrioPumpAdapter",
            dependencies: [
                .product(name: "PumpHostKit", package: "PumpHostKit"),
                .product(name: "YpsoKit", package: "PumpHostKit"),
                .product(name: "LoopKit", package: "LoopKit"),
                .product(name: "YpsoKitUI", package: "YpsoKitUI")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // The `PumpManagerUI` conformance is NOT a target here. It needs
        // `LoopKitUI`, which cannot be built for macOS at all, and SwiftPM
        // builds every target of the root package whatever a platform
        // condition says — so one target here would cost this package its
        // `swift build` and `swift test` on a developer machine. It is an
        // iOS-only package of its own, in `UI/`. See README.md.
        .testTarget(
            name: "TrioPumpAdapterTests",
            dependencies: ["TrioPumpAdapter"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)

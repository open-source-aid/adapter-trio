// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AdapterTrio",
    defaultLocalization: "en",
    platforms: [.iOS("17.6"), .macOS(.v14)],
    products: [
        .library(name: "AdapterTrio", targets: ["AdapterTrio"]),
        .library(name: "OsaidBindings", targets: ["OsaidBindings"])
    ],
    dependencies: [
        .package(url: "https://github.com/jedisct1/swift-sodium", exact: "0.11.0"),
        .package(path: "../LoopKit")
    ],
    targets: [
        // Built from the `bindings` crate; not in git. See README.
        .binaryTarget(name: "OsaidBindingsFFI", path: "Vendor/OsaidBindings.xcframework"),
        .target(name: "OsaidBindings", dependencies: ["OsaidBindingsFFI"]),
        .target(
            name: "AdapterTrio",
            dependencies: [
                "OsaidBindings",
                .product(name: "Sodium", package: "swift-sodium"),
                .product(name: "Clibsodium", package: "swift-sodium"),
                .product(name: "LoopKit", package: "LoopKit")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // `PumpManagerUI` needs `LoopKitUI`, which has no macOS build, so it
        // is an iOS-only package of its own in `UI/`.
        .testTarget(
            name: "AdapterTrioTests",
            dependencies: ["AdapterTrio", .product(name: "Sodium", package: "swift-sodium")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)

// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AdapterTrio",
    defaultLocalization: "en",
    platforms: [.iOS("17.6"), .macOS(.v14)],
    products: [
        .library(name: "TrioPumpAdapter", targets: ["TrioPumpAdapter"]),
        .library(name: "PumpHostKit", targets: ["PumpHostKit"]),
        .library(name: "OsaidBindings", targets: ["OsaidBindings"]),
        .library(name: "YpsoKit", targets: ["YpsoKit"])
    ],
    dependencies: [
        .package(url: "https://github.com/jedisct1/swift-sodium", exact: "0.11.0"),
        .package(path: "../LoopKit"),
        .package(path: "../YpsoKitUI")
    ],
    targets: [
        // Built from the `bindings` crate; not in git. See README.
        .binaryTarget(name: "OsaidBindingsFFI", path: "Vendor/OsaidBindings.xcframework"),
        .target(name: "OsaidBindings", dependencies: ["OsaidBindingsFFI"]),
        .target(
            name: "PumpHostKit",
            dependencies: [
                "OsaidBindings",
                .product(name: "Sodium", package: "swift-sodium"),
                .product(name: "Clibsodium", package: "swift-sodium")
            ]
        ),
        .target(name: "YpsoKit", dependencies: ["PumpHostKit"]),
        .target(
            name: "TrioPumpAdapter",
            dependencies: [
                "PumpHostKit",
                "YpsoKit",
                .product(name: "LoopKit", package: "LoopKit"),
                .product(name: "YpsoKitUI", package: "YpsoKitUI")
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        // `PumpManagerUI` needs `LoopKitUI`, which has no macOS build, so it
        // is an iOS-only package of its own in `UI/`.
        .testTarget(
            name: "PumpHostKitTests",
            dependencies: ["PumpHostKit", "YpsoKit", .product(name: "Sodium", package: "swift-sodium")]
        ),
        .testTarget(
            name: "TrioPumpAdapterTests",
            dependencies: ["TrioPumpAdapter"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)

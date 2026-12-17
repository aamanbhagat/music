// swift-tools-version: 6.0
import PackageDescription

// Everything the apps share. Run `scripts/build-xcframework.sh` first: it
// produces the Rust core framework and the Swift bindings this package wraps.
let package = Package(
    name: "CadenceKit",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "CadenceKit", targets: ["CadenceKit"]),
        // Small and free of the Rust core, so the share extensions can use it.
        .library(name: "CadenceShared", targets: ["CadenceShared"]),
    ],
    targets: [
        // The Rust core, compiled for each platform.
        .binaryTarget(name: "CadenceCoreFFI", path: "Frameworks/CadenceCoreFFI.xcframework"),
        // Generated Swift bindings over the core.
        .target(
            name: "CoreBindings",
            dependencies: ["CadenceCoreFFI"],
            exclude: ["README.md"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("iconv"), .linkedLibrary("resolv")]
        ),
        // What the app and its share extensions both need.
        .target(
            name: "CadenceShared",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // App model, playback and interface.
        .target(
            name: "CadenceKit",
            dependencies: ["CoreBindings", "CadenceShared"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CadenceKitTests",
            dependencies: ["CadenceKit", "CadenceShared"],
            resources: [.copy("Fixtures/tone.caf")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)

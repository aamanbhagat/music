// swift-tools-version: 6.0
import PackageDescription

// Everything the apps share. Run `scripts/build-xcframework.sh` first: it
// produces the Rust core framework and the Swift bindings this package wraps.
let package = Package(
    name: "CadenceKit",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "CadenceKit", targets: ["CadenceKit"]),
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
        // App model, playback and interface.
        .target(
            name: "CadenceKit",
            dependencies: ["CoreBindings"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CadenceKitTests",
            dependencies: ["CadenceKit"],
            resources: [.copy("Fixtures/tone.caf")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)

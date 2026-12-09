// swift-tools-version:5.9
// Stillpost for macOS. SPCore wraps the Rust protocol core's C ABI; the
// static libraries are linked from Libs/, copied there by
// Scripts/build-app.sh.
import PackageDescription

let package = Package(
    name: "Stillpost",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "SPCore"),
        .executableTarget(
            name: "Stillpost",
            dependencies: ["SPCore"],
            linkerSettings: [
                // The core's static library, copied into Libs/ by
                // Scripts/build-app.sh. Libs/ sits outside the Sources tree
                // so SwiftPM never treats the .a as an unhandled source.
                .unsafeFlags(["-L", "Libs"]),
                .linkedLibrary("stillpost"),
                .linkedLibrary("stillpost_client_core"),
            ]
        ),
    ]
)

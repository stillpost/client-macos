// swift-tools-version:5.9
// Stillpost for macOS. SPCore wraps the Rust protocol core's C ABI; the
// static library is linked by convention from SPCore's own directory
// (Sources/SPCore/libstillpost_core.a), built by Scripts/build-app.sh.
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
                // The core's static library, copied next to this package
                // by Scripts/build-app.sh; Sources/SPCore is excluded from
                // compilation, so the .a ships there and only links here.
                .unsafeFlags(["-L", "Sources/SPCore"]),
                .linkedLibrary("stillpost_core"),
                .linkedLibrary("spt_client_core"),
            ]
        ),
    ]
)

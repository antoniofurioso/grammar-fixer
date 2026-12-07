// swift-tools-version:5.9
import PackageDescription

let rustLibDir = Context.packageDirectory + "/harper-ffi/target/release"

let package = Package(
    name: "GrammarFixer",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "GrammarFixer", targets: ["GrammarFixer"]),
    ],
    targets: [
        // C header for the Rust static library.
        .target(
            name: "CHarper",
            linkerSettings: [
                .unsafeFlags(["-L", rustLibDir]),
                .linkedLibrary("harper_ffi"),
            ]
        ),
        // Swift-friendly wrapper, shared by the app and tests.
        .target(name: "HarperKit", dependencies: ["CHarper"]),
        // The menu bar app.
        .executableTarget(
            name: "GrammarFixer",
            dependencies: ["HarperKit"]
        ),
        // Step 1 smoke test.
        .executableTarget(name: "harper-test", dependencies: ["HarperKit"]),
    ]
)

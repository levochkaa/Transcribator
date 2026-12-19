// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Transcribator",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "TranscribatorBar", targets: ["TranscribatorBar"]),
    ],
    targets: [
        .target(name: "TranscribatorCore"),
        .executableTarget(name: "TranscribatorBar", dependencies: ["TranscribatorCore"]),
        // Runs the real CLI: set TRANSCRIBATOR_TEST_AUDIO to a short recording (and TRANSCRIBATOR_CLI to a build).
        .testTarget(name: "TranscribatorCoreTests", dependencies: ["TranscribatorCore"]),
    ]
)

// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Transcribator",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "transcribator", targets: ["transcribator"]),
        .executable(name: "TranscribatorBar", targets: ["TranscribatorBar"]),
    ],
    targets: [
        .target(name: "TranscribatorCore"),
        .executableTarget(name: "transcribator", dependencies: ["TranscribatorCore"]),
        .executableTarget(name: "TranscribatorBar", dependencies: ["TranscribatorCore"]),
    ]
)

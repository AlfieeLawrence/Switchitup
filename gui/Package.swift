// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GameStopadGUI",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "GameStopadCore", targets: ["GameStopadCore"]),
        .executable(name: "GameStopadGUI", targets: ["GameStopadGUI"])
    ],
    targets: [
        .target(
            name: "GameStopadCore",
            path: "Sources/GameStopadCore"
        ),
        .executableTarget(
            name: "GameStopadGUI",
            dependencies: ["GameStopadCore"],
            path: "Sources/GameStopadGUI"
        ),
        .testTarget(
            name: "GameStopadCoreTests",
            dependencies: ["GameStopadCore"],
            path: "Tests/GameStopadCoreTests"
        )
    ]
)

// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ShotPrompt",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ShotPrompt", targets: ["ShotPrompt"])
    ],
    targets: [
        .target(name: "ShotPromptKit", path: "Shared/ShotPromptKit"),
        // Everything that decides something: tested, and held to 100% line coverage.
        .target(name: "ShotPromptCore", dependencies: ["ShotPromptKit"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "ShotPromptPresentation", dependencies: ["ShotPromptCore"]),
        // The AppKit shell: windows, views, event monitors, timers, observers.
        .executableTarget(
            name: "ShotPrompt", dependencies: ["ShotPromptCore", "ShotPromptKit", "ShotPromptPresentation"],
            path: "Apps/macOS/Sources"),
        .testTarget(
            name: "ShotPromptCoreTests",
            dependencies: ["ShotPrompt", "ShotPromptCore", "ShotPromptKit", "ShotPromptPresentation"]),
    ]
)

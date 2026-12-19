// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OpenDive",
    platforms: [.macOS(.v14)],
    targets: [
        // Pure text logic for spoken replies (no AVFoundation), tested offline.
        .target(name: "SpeechCore", path: "Sources/SpeechCore"),
        // Pure shortcut logic (parse/format/conflicts/default), tested offline.
        .target(name: "HotkeyCore", path: "Sources/HotkeyCore"),
        // Pure client logic for the headless CLI: envelope, URL, arguments.
        .target(name: "ClientCore", path: "Sources/ClientCore"),
        // Parsing for the Settings > Model pickers (`opendive models --json`).
        .target(name: "ModelCore", path: "Sources/ModelCore"),
        // Pure live-child argument logic: mode gating, tested offline.
        .target(name: "LiveCore", path: "Sources/LiveCore"),
        // Pure disclosure + onboarding flow logic: recipients, consent
        // sentences, accepted-set rules, first-run state machine.
        .target(name: "DisclosureCore", path: "Sources/DisclosureCore"),
        .executableTarget(
            name: "OpenDive",
            dependencies: ["SpeechCore", "HotkeyCore", "ModelCore", "LiveCore", "DisclosureCore"],
            path: "Sources/OpenDive"
        ),
        // Headless CLI: doctor / connect / run against a protocol v1 brain.
        .executableTarget(
            name: "opendive-client",
            dependencies: ["ClientCore"],
            path: "Sources/OpenDiveClient"
        ),
        // Small AppKit window the Background-mode e2e drives over AX.
        .executableTarget(
            name: "FixtureApp",
            path: "Sources/FixtureApp"
        ),
        .testTarget(
            name: "SpeechCoreTests",
            dependencies: ["SpeechCore"],
            path: "Tests/SpeechCoreTests"
        ),
        .testTarget(
            name: "HotkeyCoreTests",
            dependencies: ["HotkeyCore"],
            path: "Tests/HotkeyCoreTests"
        ),
        .testTarget(
            name: "ClientCoreTests",
            dependencies: ["ClientCore"],
            path: "Tests/ClientCoreTests"
        ),
        .testTarget(
            name: "ModelCoreTests",
            dependencies: ["ModelCore"],
            path: "Tests/ModelCoreTests"
        ),
        .testTarget(
            name: "LiveCoreTests",
            dependencies: ["LiveCore"],
            path: "Tests/LiveCoreTests"
        ),
        .testTarget(
            name: "DisclosureCoreTests",
            dependencies: ["DisclosureCore"],
            path: "Tests/DisclosureCoreTests"
        ),
        .testTarget(
            name: "ClientExecutorTests",
            dependencies: ["OpenDive"],
            path: "Tests/ClientExecutorTests"
        ),
        .testTarget(
            name: "FixtureE2ETests",
            path: "Tests/FixtureE2ETests"
        ),
    ]
)

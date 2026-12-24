// swift-tools-version: 6.0
// SwiftUI views shared by the macOS and iOS targets of NoteTaker.xcodeproj, and the recording's
// Live Activity (ADR 0011): RecordingActivity is the small library the iOS app and its widget
// extension share, without SttKit or the core.
import PackageDescription

let package = Package(
    name: "NoteTakerUI",
    defaultLocalization: "nl",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [
        .library(name: "NoteTakerUI", targets: ["NoteTakerUI"]),
        .library(name: "RecordingActivity", targets: ["RecordingActivity"]),
    ],
    dependencies: [.package(path: "../../../../stt/apple/SttKit")],
    targets: [
        .target(
            name: "NoteTakerUI",
            dependencies: [.product(name: "SttKit", package: "SttKit"), "RecordingActivity"],
            resources: [.process("Resources")]
        ),
        .target(name: "RecordingActivity", resources: [.process("Resources")]),
        .testTarget(name: "NoteTakerUITests", dependencies: ["NoteTakerUI", "RecordingActivity"]),
    ]
)

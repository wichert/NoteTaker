// swift-tools-version: 6.0
// SwiftUI views shared by the macOS and (later) iOS targets of NoteTaker.xcodeproj.
import PackageDescription

let package = Package(
    name: "NoteTakerUI",
    defaultLocalization: "nl",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [.library(name: "NoteTakerUI", targets: ["NoteTakerUI"])],
    dependencies: [.package(path: "../../../../stt/apple/SttKit")],
    targets: [
        .target(
            name: "NoteTakerUI",
            dependencies: [.product(name: "SttKit", package: "SttKit")],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "NoteTakerUITests", dependencies: ["NoteTakerUI"]),
    ]
)

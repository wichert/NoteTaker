// swift-tools-version: 6.0
// Runs SttKit's real pipeline (decode → Silero VAD → Parakeet, through stt-core) on evaluation sets.
import PackageDescription

let package = Package(
    name: "apple-eval",
    platforms: [.macOS("27.0")],
    dependencies: [.package(path: "../../../../stt/apple/SttKit")],
    targets: [
        .executableTarget(name: "apple-eval", dependencies: [.product(name: "SttKit", package: "SttKit")]),
    ]
)

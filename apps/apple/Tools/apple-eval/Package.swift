// swift-tools-version: 6.0
// Runs SttKit's real pipeline (decode → Silero VAD → Parakeet, through stt-core) on evaluation sets.
import PackageDescription

let package = Package(
    name: "apple-eval",
    platforms: [.macOS("27.0")],
    dependencies: [.package(path: "../../../../stt/apple/SttKit")],
    targets: [
        .executableTarget(
            name: "apple-eval", dependencies: [.product(name: "SttKit", package: "SttKit")],
            // An embedded Info.plist, so macOS can ask to record the Mac's sound (`macsound`).
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                "-Xlinker", Context.packageDirectory + "/Info.plist",
            ])]),
    ]
)

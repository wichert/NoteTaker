// swift-tools-version: 6.0
// Runs SttKit's real pipeline (decode → Silero VAD → Parakeet, through stt-core) on evaluation sets.
import PackageDescription

let package = Package(
    name: "apple-eval",
    platforms: [.macOS("27.0")],
    dependencies: [
        .package(path: "../../../../stt/apple/SttKit"),
        // For `voices` only: the embeddings SttKit leaves out. The same range as SttKit's.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", .upToNextMinor(from: "0.18.6")),
    ],
    targets: [
        .executableTarget(
            name: "apple-eval",
            dependencies: [
                .product(name: "SttKit", package: "SttKit"), .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            // An embedded Info.plist, so macOS can ask to record the Mac's sound (`macsound`).
            linkerSettings: [.unsafeFlags([
                "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                "-Xlinker", Context.packageDirectory + "/Info.plist",
            ])]),
    ]
)

// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AppleBench",
    platforms: [.macOS(.v15), .iOS(.v18)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.0"),
    ],
    targets: [
        // Rust stt-core as a static library + C header, built by build-xcframework.sh.
        .binaryTarget(name: "stt_coreFFI", path: "SttCoreFFI.xcframework"),
        // UniFFI-generated Swift bindings.
        .target(name: "SttKit", dependencies: ["stt_coreFFI"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "apple-bench",
            dependencies: ["SttKit", .product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)

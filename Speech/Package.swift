// swift-tools-version: 6.2
// nearloop-speech: the helper Nearloop's mic button uses for downloaded speech models. FluidAudio runs them with
// Core ML on the Neural Engine; only its speech recognition is linked (no text-to-speech or diarization).
import PackageDescription

let package = Package(
    name: "NearloopSpeech",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6", traits: []),
    ],
    targets: [
        .executableTarget(
            name: "nearloop-speech",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)

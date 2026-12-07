// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MeetingTranscriber",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MeetingTranscriber", targets: ["MeetingTranscriber"])],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: [])
    ],
    targets: [
        .binaryTarget(
            name: "MicrosoftCognitiveServicesSpeech",
            url: "https://csspeechstorage.blob.core.windows.net/drop/1.53.1/MicrosoftCognitiveServicesSpeech-MacOSXCFramework-1.53.1.zip",
            checksum: "5d1c858ce135db215942ec4bb8281d0725a8668c4cf3dfbb30f0b3f980ac42e3"
        ),
        .executableTarget(name: "MeetingTranscriber", dependencies: [
            .product(name: "FluidAudio", package: "FluidAudio"),
            "MicrosoftCognitiveServicesSpeech"
        ])
    ],
    swiftLanguageModes: [.v5]
)

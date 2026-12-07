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
        .executableTarget(name: "MeetingTranscriber", dependencies: [
            .product(name: "FluidAudio", package: "FluidAudio")
        ])
    ],
    swiftLanguageModes: [.v5]
)

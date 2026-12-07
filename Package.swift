// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MeetingTranscriber",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MeetingTranscriber", targets: ["MeetingTranscriber"])],
    targets: [.executableTarget(name: "MeetingTranscriber")],
    swiftLanguageModes: [.v5]
)

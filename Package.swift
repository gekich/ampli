// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Ampli",
    platforms: [.macOS("15")],
    targets: [
        .executableTarget(name: "Ampli", path: "Sources/Ampli", swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)

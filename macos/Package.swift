// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Ostrzej",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Ostrzej",
            path: "Sources/Ostrzej",
            swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))]
        ),
    ]
)

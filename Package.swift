// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Midframe",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Midframe",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MidframeTests",
            dependencies: ["Midframe"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)

// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Nimbo",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Nimbo",
            path: "Sources/Nimbo",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)

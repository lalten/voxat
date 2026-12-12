// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Denoise",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Denoise",
            path: "Sources/Denoise",
            swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Ounchecked"])]
        )
    ]
)

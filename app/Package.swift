// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Denoise",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "Denoise",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/Denoise",
            swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Ounchecked"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        )
    ]
)

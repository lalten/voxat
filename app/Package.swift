// swift-tools-version:6.0
import Foundation
import PackageDescription

// DeepFilterNet, built by scripts/build-app.sh (cargo, in ../dfn) before `swift build`.
let dfnLib = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../dfn/target/release").standardizedFileURL.path

let package = Package(
    name: "Voxat",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        .package(url: "https://github.com/getsentry/sentry-cocoa", from: "8.0.0"),
    ],
    targets: [
        .target(
            name: "CDeepFilter",
            path: "Sources/CDeepFilter",
            linkerSettings: [.unsafeFlags(["-L", dfnLib]), .linkedLibrary("voxat_dfn")]
        ),
        .executableTarget(
            name: "Voxat",
            dependencies: [.product(name: "Sparkle", package: "Sparkle"),
                           .product(name: "Sentry", package: "sentry-cocoa"), "CDeepFilter"],
            path: "Sources/Voxat",
            swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-Ounchecked"])],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        )
    ]
)

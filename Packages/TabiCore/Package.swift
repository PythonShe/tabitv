// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "TabiCore",
    platforms: [.macOS(.v27)],
    products: [
        .library(name: "TabiPlayback", targets: ["TabiPlayback"]),
        .library(name: "TabiCatalog", targets: ["TabiCatalog"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    ],
    targets: [
        // Built by scripts/build-vendor.sh, never committed.
        .binaryTarget(name: "FFmpeg", path: "Vendor/FFmpeg.xcframework"),
        .target(name: "CTabiFFmpeg", dependencies: ["FFmpeg"]),
        .target(
            name: "TabiPlayback",
            dependencies: ["CTabiFFmpeg"],
            resources: [.process("Render/Shaders.metal")]
        ),
        .target(
            name: "TabiCatalog",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .executableTarget(name: "tabiprobe", dependencies: ["TabiPlayback"]),
        .testTarget(name: "TabiPlaybackTests", dependencies: ["TabiPlayback"]),
        .testTarget(name: "TabiCatalogTests", dependencies: ["TabiCatalog"]),
    ],
    swiftLanguageModes: [.v6]
)

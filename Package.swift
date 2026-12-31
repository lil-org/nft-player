// swift-tools-version: 6.2

import PackageDescription

let settings: [SwiftSetting] = [
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault")
]

let package = Package(
    name: "NFTPlayer",
    defaultLocalization: "en",
    platforms: [.macOS(.v26), .iOS(.v26), .tvOS(.v26), .visionOS(.v26)],
    products: [
        .executable(name: "player-catalog", targets: ["PlayerCatalogTool"]),
        .library(name: "PlayerCore", targets: ["PlayerCatalog", "PlayerMedia", "PlayerMediaCache", "PlayerPlayback", "PlayerSync"]),
        .library(name: "PlayerMediaCache", targets: ["PlayerMediaCache"]),
        .library(name: "PlayerCatalog", targets: ["PlayerCatalog"])
    ],
    targets: [
        .target(name: "PlayerCatalog", swiftSettings: settings),
        .executableTarget(name: "PlayerCatalogTool", dependencies: ["PlayerCatalog"], swiftSettings: settings),
        .target(name: "PlayerMedia", dependencies: ["PlayerCatalog"], swiftSettings: settings),
        .target(name: "PlayerMediaCache", dependencies: ["PlayerMedia", "PlayerCatalog", "PlayerPlayback"], swiftSettings: settings),
        .target(name: "PlayerPlayback", dependencies: ["PlayerCatalog"], swiftSettings: settings),
        .target(name: "PlayerSync", swiftSettings: settings),
        .testTarget(name: "PlayerCatalogTests", dependencies: ["PlayerCatalog"], swiftSettings: settings),
        .testTarget(name: "PlayerCatalogToolTests", dependencies: ["PlayerCatalogTool", "PlayerCatalog"], swiftSettings: settings),
        .testTarget(name: "PlayerMediaTests", dependencies: ["PlayerMedia"], swiftSettings: settings),
        .testTarget(name: "PlayerMediaCacheTests", dependencies: ["PlayerMediaCache", "PlayerMedia", "PlayerPlayback"], swiftSettings: settings),
        .testTarget(name: "PlayerPlaybackTests", dependencies: ["PlayerPlayback", "PlayerCatalog"], swiftSettings: settings),
        .testTarget(name: "PlayerSyncTests", dependencies: ["PlayerSync"], swiftSettings: settings)
    ],
    swiftLanguageModes: [.v6]
)

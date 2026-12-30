// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SymfoniumPlayer",
    platforms: [
        .iOS(.v18)
    ],
    products: [
        .library(name: "Core", targets: ["Core"]),
        .library(name: "RemoteProviders", targets: ["RemoteProviders"]),
        .library(name: "AudioEngine", targets: ["AudioEngine"]),
        .library(name: "Casting", targets: ["Casting"]),
        .library(name: "SymfoniumCarPlay", targets: ["SymfoniumCarPlay"]),
        .library(name: "Indexer", targets: ["Indexer"]),
        .library(name: "Features", targets: ["Features"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/amosavian/AMSMB2.git", from: "4.0.3"),
        .package(url: "https://github.com/sbooth/SFBAudioEngine.git", from: "0.14.0"),
        .package(url: "https://github.com/googlecast/google-cast-ios-sdk.git", from: "4.8.6")
    ],
    targets: [
        .target(
            name: "Core",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift")
            ],
            path: "App/Sources/Core"
        ),
        .target(
            name: "RemoteProviders",
            dependencies: [
                "Core",
                .product(name: "AMSMB2", package: "AMSMB2")
            ],
            path: "App/Sources/RemoteProviders"
        ),
        .target(
            name: "AudioEngine",
            dependencies: [
                "Core",
                "RemoteProviders",
                .product(name: "SFBAudioEngine", package: "SFBAudioEngine")
            ],
            path: "App/Sources/AudioEngine"
        ),
        .target(
            name: "Casting",
            dependencies: [
                "Core",
                "RemoteProviders",
                "AudioEngine",
                "Indexer",
                .product(name: "GoogleCastDynamic", package: "google-cast-ios-sdk")
            ],
            path: "App/Sources/Casting"
        ),
        .target(
            name: "SymfoniumCarPlay",
            dependencies: [
                "Core",
                "AudioEngine",
                "Indexer"
            ],
            path: "App/Sources/CarPlay"
        ),
        .target(
            name: "Indexer",
            dependencies: [
                "Core",
                "RemoteProviders"
            ],
            path: "App/Sources/Indexer"
        ),
        .target(
            name: "Features",
            dependencies: [
                "Core",
                "RemoteProviders",
                "AudioEngine",
                "Casting",
                "Indexer"
            ],
            path: "App/Sources/Features"
        ),
        .testTarget(
            name: "CoreTests",
            dependencies: ["Core"],
            path: "App/Tests/CoreTests"
        ),
        .testTarget(
            name: "RemoteProvidersTests",
            dependencies: ["RemoteProviders", "Core"],
            path: "App/Tests/RemoteProvidersTests"
        ),
        .testTarget(
            name: "AudioEngineTests",
            dependencies: ["AudioEngine", "Core"],
            path: "App/Tests/AudioEngineTests"
        ),
        .testTarget(
            name: "CastingTests",
            dependencies: ["Casting", "Core", "AudioEngine", "RemoteProviders", "Indexer"],
            path: "App/Tests/CastingTests"
        ),
        .testTarget(
            name: "IndexerTests",
            dependencies: ["Indexer", "Core"],
            path: "App/Tests/IndexerTests"
        )
    ]
)

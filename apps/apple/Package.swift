// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Scena",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "ScenaDesignSystem", targets: ["ScenaDesignSystem"]),
        .library(name: "ScenaEngine", targets: ["ScenaEngine"]),
        .library(name: "WebChannelCore", targets: ["WebChannelCore"]),
        .library(name: "ScenaPluginSDK", targets: ["ScenaPluginSDK"]),
        .library(name: "RatingsCore", targets: ["RatingsCore"]),
        .library(name: "LibraryPlugin", targets: ["LibraryPlugin"]),
        .library(name: "PodcastsPlugin", targets: ["PodcastsPlugin"]),
        .library(name: "TubeWallCore", targets: ["TubeWallCore"]),
        .library(name: "TubeWallPlugin", targets: ["TubeWallPlugin"]),
        .library(name: "StreamingChannelsPlugin", targets: ["StreamingChannelsPlugin"]),
        .executable(name: "scena", targets: ["ScenaApp"])
    ],
    targets: [
        .target(
            name: "SpinaGenerated",
            path: "Generated",
            exclude: ["Localizable.xcstrings"]
        ),
        .target(
            name: "ScenaDesignSystem",
            dependencies: ["SpinaGenerated"],
            path: "Sources/ScenaDesignSystem",
            resources: [
                .copy("Resources")
            ]
        ),
        .target(
            name: "ScenaEngine",
            path: "Sources/ScenaEngine"
        ),
        .target(
            name: "WebChannelCore",
            dependencies: ["RatingsCore"],
            path: "Sources/WebChannelCore"
        ),
        .target(
            name: "ScenaPluginSDK",
            dependencies: ["ScenaDesignSystem", "WebChannelCore"],
            path: "Sources/ScenaPluginSDK"
        ),
        .target(
            name: "CSpinaKernel",
            path: "Sources/CSpinaKernel",
            publicHeadersPath: "include"
        ),
        .target(
            name: "RatingsCore",
            dependencies: ["CSpinaKernel", "SpinaGenerated"],
            path: "Sources/RatingsCore",
            linkerSettings: [
                .linkedLibrary("z")
            ]
        ),
        .target(
            name: "LibraryPlugin",
            dependencies: ["ScenaPluginSDK", "ScenaDesignSystem", "ScenaEngine", "RatingsCore"],
            path: "Sources/LibraryPlugin"
        ),
        .target(
            name: "PodcastsPlugin",
            dependencies: ["ScenaPluginSDK", "ScenaDesignSystem"],
            path: "Sources/PodcastsPlugin"
        ),
        .target(
            name: "TubeWallCore",
            path: "Sources/TubeWallCore"
        ),
        .target(
            name: "TubeWallPlugin",
            dependencies: ["TubeWallCore", "ScenaPluginSDK", "ScenaDesignSystem", "ScenaEngine"],
            path: "Sources/TubeWallPlugin"
        ),
        .target(
            name: "StreamingChannelsPlugin",
            dependencies: ["WebChannelCore", "ScenaPluginSDK", "ScenaDesignSystem"],
            path: "Sources/StreamingChannelsPlugin",
            resources: [.copy("Resources/NetflixSubtitles.js")]
        ),
        .executableTarget(
            name: "ScenaApp",
            dependencies: [
                "ScenaDesignSystem",
                "ScenaEngine",
                "WebChannelCore",
                "ScenaPluginSDK",
                "RatingsCore",
                "LibraryPlugin",
                "PodcastsPlugin",
                "TubeWallPlugin",
                "StreamingChannelsPlugin"
            ],
            path: "Sources/ScenaApp"
        ),
        .testTarget(
            name: "ScenaTests",
            dependencies: [
                "ScenaApp",
                "ScenaEngine",
                "WebChannelCore",
                "ScenaPluginSDK",
                "RatingsCore",
                "LibraryPlugin",
                "PodcastsPlugin",
                "TubeWallCore",
                "TubeWallPlugin",
                "StreamingChannelsPlugin",
                "ScenaDesignSystem"
            ],
            path: "Tests/ScenaTests"
        )
    ]
)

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
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15"
        ),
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
            dependencies: ["RatingsCore"],
            path: "Sources/ScenaEngine"
        ),
        .target(
            name: "WebChannelCore",
            dependencies: ["RatingsCore"],
            path: "Sources/WebChannelCore"
        ),
        .target(
            name: "ScenaPluginSDK",
            dependencies: ["ScenaDesignSystem", "WebChannelCore", "RatingsCore"],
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
            dependencies: ["ScenaPluginSDK", "ScenaDesignSystem", "RatingsCore"],
            path: "Sources/PodcastsPlugin"
        ),
        .target(
            name: "TubeWallCore",
            dependencies: ["RatingsCore"],
            path: "Sources/TubeWallCore"
        ),
        .target(
            name: "TubeWallPlugin",
            dependencies: ["TubeWallCore", "ScenaPluginSDK", "ScenaDesignSystem", "ScenaEngine", "RatingsCore"],
            path: "Sources/TubeWallPlugin"
        ),
        .target(
            name: "StreamingChannelsPlugin",
            dependencies: ["WebChannelCore", "ScenaPluginSDK", "ScenaDesignSystem", "RatingsCore"],
            path: "Sources/StreamingChannelsPlugin"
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
                "StreamingChannelsPlugin",
                "Sparkle"
            ],
            path: "Sources/ScenaApp",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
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

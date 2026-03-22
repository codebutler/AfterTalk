// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "AfterTalk",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        // AFP Protocol Library - can be used standalone
        .library(
            name: "AFPProtocol",
            targets: ["AFPProtocol"]
        ),
        // AFP CLI client
        .executable(
            name: "aft",
            targets: ["AfterTalkCLI"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.2.0"),
        .package(url: "https://github.com/andybest/linenoise-swift", from: "0.0.3"),
        .package(url: "https://github.com/apple/swift-log", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-binary-parsing.git", branch: "main"),
        .package(path: "SwiftImGui"),
    ],
    targets: [
        // Shared AFP Protocol definitions
        .target(
            name: "Shared",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Libraries/Shared"
        ),

        // AFP Protocol implementation
        .target(
            name: "AFPProtocol",
            dependencies: [
                "Shared",
                "Utilities",
                "AppleTalkCore",
                .product(name: "BinaryParsing", package: "swift-binary-parsing"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            path: "Libraries/AFPProtocol"
        ),

        .target(
            name: "AppleTalkCore",
            dependencies: [
                "Utilities",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            path: "Libraries/AppleTalkCore"
        ),

        // Utilities
        .target(
            name: "Utilities",
            dependencies: [
                .product(name: "BinaryParsing", package: "swift-binary-parsing"),
            ],
            path: "Libraries/Utilities",
            swiftSettings: [
                .enableExperimentalFeature("Lifetimes"),
            ]
        ),

        // WebDAV Server library
        .target(
            name: "WebDAVServer",
            dependencies: [
                "AFPProtocol",
                "Utilities",
                "Shared",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Libraries/WebDAVServer"
        ),

        // SMB Server library - exposes AFP via SMB2/3 for Finder access
        .target(
            name: "SMBServer",
            dependencies: [
                "AFPProtocol",
                "Utilities",
                "Shared",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Libraries/SMBServer"
        ),

        // CLI client
        .executableTarget(
            name: "AfterTalkCLI",
            dependencies: [
                "AFPProtocol",
                "AppleTalkCore",
                "WebDAVServer",
                "SMBServer",
                "Utilities",
                "Shared",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "LineNoise", package: "linenoise-swift"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Apps/AfterTalkCLI"
        ),

        // GUI client (macOS only, ImGui-based)
        .executableTarget(
            name: "AfterTalkGUI",
            dependencies: [
                "AFPProtocol",
                "AppleTalkCore",
                "Utilities",
                "Shared",
                .product(name: "SwiftImGui", package: "SwiftImGui"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Apps/AfterTalkGUI",
            resources: [
                .copy("Resources/Icons"),
                .copy("Resources/Fonts"),
            ],
            swiftSettings: [
                .interoperabilityMode(.Cxx),
            ]
        ),

        // Tests - organized by library
        .testTarget(
            name: "AppleTalkCoreTests",
            dependencies: ["AppleTalkCore", "AFPProtocol", "AfterTalkCLI"],
            path: "Tests/AppleTalkCoreTests"
        ),
        .testTarget(
            name: "UtilitiesTests",
            dependencies: ["Utilities"],
            path: "Tests/UtilitiesTests"
        ),
        .testTarget(
            name: "SMBServerTests",
            dependencies: ["SMBServer", "AFPProtocol"],
            path: "Tests/SMBServerTests"
        ),
        .testTarget(
            name: "WebDAVServerTests",
            dependencies: ["WebDAVServer", "AFPProtocol"],
            path: "Tests/WebDAVServerTests"
        ),
        .testTarget(
            name: "SharedTests",
            dependencies: ["Shared"],
            path: "Tests/SharedTests"
        ),
        .testTarget(
            name: "AFPProtocolTests",
            dependencies: ["AFPProtocol"],
            path: "Tests/AFPProtocolTests"
        ),
    ]
)

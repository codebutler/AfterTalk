// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "AfterTalk",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        // AFP Protocol Library - can be used standalone
        .library(
            name: "AFPProtocol",
            targets: ["AFPProtocol"]
        ),
        // AFP Server Library - AFP file server implementation
        .library(
            name: "AFPServer",
            targets: ["AFPServer"]
        ),
        // AFP Session Library - High-level session management
        .library(
            name: "AFPSession",
            targets: ["AFPSession"]
        ),
        // AppleTalk Core - Transport layer and discovery
        .library(
            name: "AppleTalkCore",
            targets: ["AppleTalkCore"]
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

        // AFP Server library - AFP file server implementation
        .target(
            name: "AFPServer",
            dependencies: [
                "AFPProtocol",
                "AppleTalkCore",
                "Utilities",
                "Shared",
                .product(name: "BinaryParsing", package: "swift-binary-parsing"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Libraries/AFPServer"
        ),

        // AFP Session library - High-level session management for client apps
        .target(
            name: "AFPSession",
            dependencies: [
                "AFPProtocol",
                "AppleTalkCore",
                "Utilities",
                "Shared",
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Libraries/AFPSession"
        ),

        // CLI client
        .executableTarget(
            name: "AfterTalkCLI",
            dependencies: [
                "AFPProtocol",
                "AFPServer",
                "AFPSession",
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

        // Tests - organized by library
        .testTarget(
            name: "AppleTalkCoreTests",
            dependencies: ["AppleTalkCore", "AFPProtocol"],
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
        .testTarget(
            name: "AFPServerTests",
            dependencies: ["AFPServer", "AFPProtocol", "AppleTalkCore"],
            path: "Tests/AFPServerTests"
        ),
        .testTarget(
            name: "AFPSessionTests",
            dependencies: ["AFPSession", "AFPProtocol", "AFPServer", "AppleTalkCore", "Shared"],
            path: "Tests/AFPSessionTests"
        ),
    ]
)

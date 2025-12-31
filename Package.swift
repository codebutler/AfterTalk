// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "ClassicShare",
    platforms: [
        .macOS(.v14)  // macOS 26 (Tahoe) when released; using 14 for development
    ],
    products: [
        // AFP Protocol Library - can be used standalone
        .library(
            name: "AFPProtocol",
            targets: ["AFPProtocol"]
        ),
        // AFP CLI client
        .executable(
            name: "csafp",
            targets: ["ClassicShareCLI"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.2.0"),
        .package(url: "https://github.com/andybest/linenoise-swift", from: "0.0.3"),
    ],
    targets: [
        // Shared AFP Protocol definitions
        .target(
            name: "Shared",
            dependencies: [],
            path: "Shared"
        ),

        // AFP Protocol implementation
        .target(
            name: "AFPProtocol",
            dependencies: ["Shared", "Utilities"],
            path: "ClassicShareFS/Protocol"
        ),

        // Utilities
        .target(
            name: "Utilities",
            dependencies: [],
            path: "ClassicShareFS/Utilities"
        ),

        // CLI client
        .executableTarget(
            name: "ClassicShareCLI",
            dependencies: [
                "AFPProtocol",
                "Utilities",
                "Shared",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "LineNoise", package: "linenoise-swift"),
            ],
            path: "Sources/ClassicShareCLI"
        ),

        // Tests
        .testTarget(
            name: "AFPProtocolTests",
            dependencies: ["AFPProtocol", "Utilities"],
            path: "Tests/ClassicShareFSTests"
        ),
    ]
)

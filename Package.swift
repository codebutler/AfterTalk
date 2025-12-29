// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "RetroMount",
    platforms: [
        .macOS(.v14)  // macOS 26 (Tahoe) when released; using 14 for development
    ],
    products: [
        // AFP Protocol Library - can be used standalone
        .library(
            name: "AFPProtocol",
            targets: ["AFPProtocol"]
        ),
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
            path: "RetroMountFS/Protocol"
        ),

        // Utilities
        .target(
            name: "Utilities",
            dependencies: [],
            path: "RetroMountFS/Utilities"
        ),

        // Tests
        .testTarget(
            name: "AFPProtocolTests",
            dependencies: ["AFPProtocol", "Utilities"],
            path: "Tests/RetroMountFSTests"
        ),
    ]
)

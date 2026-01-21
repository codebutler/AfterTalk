// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "ClassicShare",
    platforms: [
        .macOS(.v13),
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
        .package(url: "https://github.com/apple/swift-log", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-binary-parsing.git", branch: "main"),
    ],
    targets: [
        // libsmb2 C library for SMB2/3 protocol support
        .target(
            name: "libsmb2",
            path: "Dependencies/libsmb2",
            exclude: [
                "lib/ps2",
                "lib/libsmb2.syms",
                "lib/CMakeLists.txt",
                "lib/Makefile.am",
                "lib/Makefile.AMIGA",
                "lib/Makefile.AMIGA_AROS",
                "lib/Makefile.AMIGA_OS3",
                "lib/Makefile.PS3_PPU",
                "cmake",
                "doc",
                "examples",
                "tests",
                "utils",
                "packaging",
                "Xbox",
                ".github",
                "CMakeLists.txt",
                "Makefile.am",
                "README",
                "INSTALL",
                "COPYING",
                "configure.ac",
            ],
            sources: ["lib"],
            publicHeadersPath: "include/smb2",
            cSettings: [
                .define("HAVE_CONFIG_H"),
                .headerSearchPath("include/apple"),
                .headerSearchPath("include"),
                .headerSearchPath("lib"),
            ]
        ),
        // Shared AFP Protocol definitions
        .target(
            name: "Shared",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Shared",
            exclude: ["AppleTalkCore"]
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
            path: "ClassicShareFS/Protocol"
        ),

        .target(
            name: "AppleTalkCore",
            dependencies: [
                "Utilities",
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            path: "Shared/AppleTalkCore"
        ),

        // Utilities
        .target(
            name: "Utilities",
            dependencies: [
                .product(name: "BinaryParsing", package: "swift-binary-parsing"),
            ],
            path: "ClassicShareFS/Utilities",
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
            path: "Sources/WebDAVServer"
        ),

        // SMB Server library - exposes AFP via SMB2/3 for Finder access
        .target(
            name: "SMBServer",
            dependencies: [
                "AFPProtocol",
                "Utilities",
                "Shared",
                "libsmb2",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
            ],
            path: "Sources/SMBServer"
        ),

        // CLI client
        .executableTarget(
            name: "ClassicShareCLI",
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
            path: "Sources/ClassicShareCLI"
        ),

        // Tests
        .testTarget(
            name: "AFPProtocolTests",
            dependencies: ["AFPProtocol", "Utilities", "ClassicShareCLI", "WebDAVServer", "AppleTalkCore"],
            path: "Tests/ClassicShareFSTests"
        ),
    ]
)

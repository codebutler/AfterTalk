// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription
import Foundation

// Swift 6.4 is the supported version. Xcode 26.6 has 6.3.3, which works too; 6.2 does not.
#if compiler(<6.3)
#error("AfterTalk needs Swift 6.4 or newer. See CLAUDE.md for how to install it.")
#endif

/// Every platform but WASI. swift-nio (NIOPosix needs Dispatch and sockets)
/// is not built for wasm; the files that use it are `#if !os(WASI)`.
let nonWASI: [Platform] = [.macOS, .linux, .iOS, .tvOS, .watchOS, .visionOS, .windows, .android, .openbsd]

var packageDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.2.0"),
    .package(url: "https://github.com/andybest/linenoise-swift", from: "0.0.3"),
    .package(url: "https://github.com/apple/swift-log", from: "1.5.0"),
    .package(url: "https://github.com/apple/swift-nio", from: "2.106.1"),
    .package(url: "https://github.com/apple/swift-nio-ssl", from: "2.39.1"),
    .package(url: "https://github.com/apple/swift-crypto", from: "5.4.0"),
    .package(url: "https://github.com/scinfu/SwiftSoup", from: "2.7.5"),
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
    // Upstream 0.0.3+ imports FoundationEssentials where it exists (no ICU on WASI).
    .package(url: "https://github.com/apple/swift-binary-parsing.git", exact: "0.0.4"),
    .package(path: "Packages/CLibDataChannel"),
]

var packageTargets: [Target] = [
    // Zero-dependency C99 64-bit CIOS Montgomery modular exponentiation (macOS, Linux, WASI)
    .target(
        name: "CBigIntMath",
        path: "Sources/CBigIntMath"
    ),

    // Limits the Linux packages' network capabilities to one group; empty elsewhere
    .target(
        name: "CLinuxCapabilities",
        path: "Sources/CLinuxCapabilities"
    ),

    // ML-DSA-65 and ML-KEM-768 from swift-nio-ssl's BoringSSL, for macOS versions before 26 too
    .target(
        name: "CPostQuantum",
        dependencies: [.product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI))],
        path: "Sources/CPostQuantum"
    ),

    // Hybrid (post-quantum and classical) keys, signatures and encrypted records
    .target(
        name: "HybridCrypto",
        dependencies: [
            .target(name: "CPostQuantum", condition: .when(platforms: nonWASI)),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
            .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI)),
        ]
    ),

    // One HTTP(S) request per connection over SwiftNIO, for telemetry, crash reports and update checks
    .target(
        name: "OneShotHTTP",
        dependencies: [
            .target(name: "HybridCrypto", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Shared AFP Protocol definitions
    .target(
        name: "Shared",
        dependencies: [
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),

    // AFP Protocol implementation
    .target(
        name: "AFPProtocol",
        dependencies: [
            "Shared",
            "ClassicMacFormats",
            "Utilities",
            "AppleTalkCore",
            .product(name: "BinaryParsing", package: "swift-binary-parsing"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // AppleTalk Core - Transport layer and discovery
    .target(
        name: "AppleTalkCore",
        dependencies: [
            "Utilities",
            .target(name: "CLinuxCapabilities", condition: .when(platforms: [.linux])),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Apple Network Assistant (ANA) admin client, wire codecs & framebuffer compositor
    .target(
        name: "AppleNetworkAssistant",
        dependencies: [
            "AppleTalkCore",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),

    // Farallon / Netopia Timbuktu Pro wire protocol, QDP framebuffer decoder, auth & client
    .target(
        name: "TimbuktuProtocol",
        dependencies: [
            "AppleTalkCore",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Built-in Phase 2 AppleTalk Internet Router (EtherTalk, LToUDP, AURP)
    .target(
        name: "AppleTalkRouter",
        dependencies: [
            "AppleTalkCore",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Serverless P2P Trusted Peers (Trystero/Nostr signaling + encrypted UDP hole-punching)
    .target(
        name: "AppleTalkP2P",
        dependencies: [
            "AfterTalkChat",
            "AppleTalkCore",
            "AppleTalkRouter",
            "AFPServer",
            "ClassicMacFormats",
            "Utilities",
            .target(name: "HybridCrypto", condition: .when(platforms: nonWASI)),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOWebSocket", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI)),
            .product(name: "CLibDataChannel", package: "CLibDataChannel", condition: .when(platforms: nonWASI)),
        ],
        swiftSettings: [.enableExperimentalFeature("Extern", .when(platforms: [.wasi]))]
    ),

    // PAP (Printer Access Protocol), RFC 1179 LPR, PostScript DSC 2.0, and LaserWriter Utility
    .target(
        name: "PAPProtocol",
        dependencies: [
            "AppleTalkCore",
            "ClassicMacArchives",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOConcurrencyHelpers", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // AirPrint / IPP 2.0-to-AppleTalk printer bridge (RFC 8010/8011, PWG 5100.14, Apple URF, PWG-Raster)
    .target(
        name: "AirPrintBridge",
        dependencies: [
            "PAPProtocol",
            "AppleTalkCore",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // MacIP / KIP Gateway (IP over AppleTalk, DDP type 22 + zero-root userspace NAT)
    .target(
        name: "MacIPGateway",
        dependencies: [
            "AppleTalkCore",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Network Time Server (Classic Mac TimeLord over AppleTalk ATP + RFC 4330 SNTP/NTP)
    .target(
        name: "TimeServer",
        dependencies: [
            "AppleTalkCore",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Chat rooms for classic Macs, in the protocol of GlobalTalk Chat
    .target(
        name: "AfterTalkChat",
        dependencies: [
            "AppleTalkCore",
            .target(name: "HybridCrypto", condition: .when(platforms: nonWASI)),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
            "TimeServer",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),

    // AppleTalk Remote Access Protocol (ARAP 1.0/2.0) & PPP (RFC 1661/1662/1332) dial-in server
    .target(
        name: "ARAPServer",
        dependencies: [
            "AppleTalkCore",
            "AppleTalkRouter",
            "MacIPGateway",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Program Linking / PPC Toolbox (Remote Apple Events over ADSP & eppc://)
    .target(
        name: "PPCToolbox",
        dependencies: [
            "AppleTalkCore",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Pure-Swift, WASI-safe AppleScript interpreter, syntax highlighter & live 'aete' resolver
    .target(
        name: "AppleScriptEngine",
        dependencies: [
            "PPCToolbox",
            "AppleTalkCore",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),
    // Classic Mac NetBoot Server (TFTP + BSDP ProxyDHCP + optional NetBoot 1.0 BOOTP backed by AFPServer)
    .target(
        name: "NetBootServer",
        dependencies: [
            "AppleTalkCore",
            "AFPServer",
            "AFPSession",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Retro HTTP Proxy & TLS Downgrade Bridge (mini stunnel) for Classic Mac internet apps
    .target(
        name: "RetroProxy",
        dependencies: [
            .target(name: "HybridCrypto", condition: .when(platforms: nonWASI)),
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "SwiftSoup", package: "SwiftSoup", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOTLS", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI)),
        ]
    ),
    // Utilities
    .target(
        name: "Utilities",
        dependencies: [
            "CBigIntMath",
            .product(name: "BinaryParsing", package: "swift-binary-parsing"),
        ],
        swiftSettings: [
            .enableExperimentalFeature("Lifetimes"),
        ]
    ),

    // Classic Mac file formats: Type and Creator, resource forks, pictures, sounds and HyperCard stacks
    .target(
        name: "ClassicMacFormats",
        dependencies: [
            "Utilities",
            .product(name: "BinaryParsing", package: "swift-binary-parsing"),
        ],
        swiftSettings: [
            .enableExperimentalFeature("Lifetimes"),
        ]
    ),

    // Pure-Swift Classic Mac archive, encoding, and HFS disk image library
    .target(
        name: "ClassicMacArchives",
        dependencies: [
            "ClassicMacFormats",
            "Utilities",
        ]
    ),

    // AFP Server library - AFP file server implementation
    .target(
        name: "AFPServer",
        dependencies: [
            "AFPProtocol",
            "AppleTalkCore",
            .target(name: "ClassicMacArchives", condition: .when(platforms: nonWASI)),
            "ClassicMacFormats",
            "Utilities",
            "Shared",
            .product(name: "BinaryParsing", package: "swift-binary-parsing"),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // AFP Session library - High-level session management for client apps
    .target(
        name: "AFPSession",
        dependencies: [
            "AFPProtocol",
            "AppleTalkCore",
            "ClassicMacFormats",
            "Utilities",
            "Shared",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),

    // Pure-Swift Linux FUSE 3 filesystem & wire protocol for AFP volumes
    .target(
        name: "AFPFuse",
        dependencies: [
            "AFPProtocol",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),

    // Application-facing client services shared by client apps and tests
    .target(
        name: "AfterTalkClient",
        dependencies: [
            .target(name: "HybridCrypto", condition: .when(platforms: nonWASI)),
            "AFPProtocol",
            "AFPSession",
            "AppleTalkCore",
            "AppleNetworkAssistant",
            "TimbuktuProtocol",
            "PAPProtocol",
            "PPCToolbox",
            "ClassicMacArchives",
            "OneShotHTTP",
            "ClassicMacFormats",
            "Utilities",
            "Shared",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Shared headless daemon supervisor, versioned daemon.json config & remote control plane
    .target(
        name: "AfterTalkDaemon",
        dependencies: [
            "AFPProtocol",
            "AFPServer",
            "AFPSession",
            "AfterTalkClient",
            "AppleTalkCore",
            "AppleTalkRouter",
            "AppleTalkP2P",
            "AppleNetworkAssistant",
            "TimbuktuProtocol",
            "ClassicMacArchives",
            "MacIPGateway",
            "PAPProtocol",
            "AirPrintBridge",
            "PPCToolbox",
            "AppleScriptEngine",
            "AfterTalkChat",
            "TimeServer",
            "ARAPServer",
            "NetBootServer",
            "RetroProxy",
            .target(name: "HybridCrypto", condition: .when(platforms: nonWASI)),
            "Utilities",
            "Shared",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOConcurrencyHelpers", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOWebSocket", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI)),
        ]
    ),

    // Model Context Protocol (MCP) server library built on modelcontextprotocol/swift-sdk
    .target(
        name: "AfterTalkMCP",
        dependencies: [
            "AFPProtocol",
            "AFPServer",
            "AFPSession",
            .target(name: "AFPFuse", condition: .when(platforms: nonWASI)),
            "AfterTalkClient",
            "AfterTalkDaemon",
            "AppleTalkCore",
            "AppleTalkRouter",
            "AppleTalkP2P",
            "AppleNetworkAssistant",
            "TimbuktuProtocol",
            "ClassicMacArchives",
            "MacIPGateway",
            "PAPProtocol",
            "AirPrintBridge",
            "PPCToolbox",
            "AppleScriptEngine",
            "AfterTalkChat",
            "TimeServer",
            "ARAPServer",
            "NetBootServer",
            "RetroProxy",
            "ClassicMacFormats",
            "Utilities",
            "Shared",
            .product(name: "MCP", package: "swift-sdk", condition: .when(platforms: nonWASI)),
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),

    // The embedder ABI's station, records and host-backed volume. Plain
    // Swift, built on every platform so it type-checks natively.
    .target(
        name: "AfterTalkEmbedKit",
        dependencies: [
            "AppleTalkCore",
            "AFPProtocol",
            "AFPServer",
            "AFPSession",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),

    // Swift concurrency run by the host page or program instead of blocking.
    // Used by both wasm modules; empty off WASI.
    .target(name: "HostPolledExecutor"),

    // The wasm reactor module (imports and exports). Off WASI it
    // builds to an empty executable.
    .executableTarget(
        name: "AfterTalkEmbed",
        dependencies: [
            "AfterTalkEmbedKit",
            "HostPolledExecutor",
            .product(name: "Logging", package: "swift-log"),
        ],
        swiftSettings: [
            .enableExperimentalFeature("Extern"),
        ],
        linkerSettings: [
            .unsafeFlags(["-Xclang-linker", "-mexec-model=reactor"], .when(platforms: [.wasi])),
        ]
    ),

    // CLI client: everything but the program's entry point
    .target(
        name: "AfterTalkCLI",
        dependencies: [
            "AFPProtocol",
            "AFPServer",
            "AFPSession",
            "AFPFuse",
            "AfterTalkClient",
            "AfterTalkDaemon",
            "AfterTalkMCP",
            "AppleTalkCore",
            "AppleTalkRouter",
            "AppleTalkP2P",
            "AppleNetworkAssistant",
            "TimbuktuProtocol",
            "ClassicMacArchives",
            "CrashReporting",
            "MacIPGateway",
            "PAPProtocol",
            "AirPrintBridge",
            "PPCToolbox",
            "AppleScriptEngine",
            "AfterTalkChat",
            "TimeServer",
            "ARAPServer",
            "NetBootServer",
            "RetroProxy",
            "ClassicMacFormats",
            "Utilities",
            "Shared",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
            .product(name: "LineNoise", package: "linenoise-swift"),
            .product(name: "Logging", package: "swift-log"),
        ]
    ),

    // The `aft` program. Nothing but `main` may be here, and no test target may depend on it: an asynchronous
    // `main` has the same inner symbol (`async_Main`) in every module, and macOS links all tests into one program.
    // In an optimized build the test program then ran `aft` instead of the tests.
    .executableTarget(name: "AftProgram", dependencies: ["AfterTalkCLI"]),

    // Helpers shared by the test targets below. Not a product, so nothing ships it.
    .target(
        name: "TestSupport",
        dependencies: [
            "AFPProtocol", "AFPServer", "AppleTalkCore", "AppleNetworkAssistant", "ClassicMacArchives", "TimbuktuProtocol",
            "ClassicMacFormats",
            "Utilities",
        ],
        path: "Tests/TestSupport"
    ),

    // Tests - organized by library
    .testTarget(
        name: "AppleTalkCoreTests",
        dependencies: [
            "TestSupport", "AppleTalkCore", "AFPProtocol",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ]
    ),
    .testTarget(
        name: "UtilitiesTests",
        dependencies: ["Utilities"]
    ),
    .testTarget(
        name: "ClassicMacFormatsTests",
        dependencies: ["ClassicMacFormats", "Utilities"]
    ),
    .testTarget(
        name: "ClassicMacArchivesTests",
        dependencies: ["TestSupport", "ClassicMacArchives", "ClassicMacFormats", "Utilities"]
    ),
    .testTarget(
        name: "SharedTests",
        dependencies: ["Shared"]
    ),
    .testTarget(
        name: "AFPProtocolTests",
        dependencies: [
            "ClassicMacFormats",
            "AFPProtocol",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ]
    ),
    .testTarget(
        name: "AfterTalkClientTests",
        dependencies: [
            "ClassicMacFormats",
            "TestSupport",
            "AfterTalkClient",
            "AFPProtocol",
            "AFPSession",
            "AFPServer",
            "AppleTalkCore",
            "AppleNetworkAssistant",
            "TimbuktuProtocol",
            "PAPProtocol",
            "PPCToolbox",
            "Shared",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "OneShotHTTPTests",
        dependencies: [
            "OneShotHTTP",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "CrashReportingTests",
        dependencies: [
            "CrashReporting",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "AFPServerTests",
        dependencies: ["TestSupport", "AFPServer", "AFPProtocol", "AppleTalkCore", "ClassicMacArchives", "ClassicMacFormats", "Utilities"]
    ),
    .testTarget(
        name: "AFPSessionTests",
        dependencies: [
            "ClassicMacFormats",
            "TestSupport",
            "AFPSession", "AFPProtocol", "AFPServer", "AppleTalkCore", "Shared", "AfterTalkEmbedKit",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),
    .testTarget(
        name: "AFPFuseTests",
        dependencies: [
            "AFPFuse", "AFPProtocol", "AFPServer", "AppleTalkCore", "ClassicMacFormats", "Utilities", "Shared",
        ]
    ),
    .testTarget(
        name: "PAPProtocolTests",
        dependencies: [
            "TestSupport",
            "PAPProtocol", "AppleTalkCore", "ClassicMacArchives", "ClassicMacFormats", "Utilities",
            .product(name: "NIOConcurrencyHelpers", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "AirPrintBridgeTests",
        dependencies: [
            "TestSupport", "AirPrintBridge", "PAPProtocol", "AppleTalkCore", "ClassicMacFormats", "Utilities",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "MacIPGatewayTests",
        dependencies: [
            "TestSupport",
            "MacIPGateway", "AppleTalkCore", "Utilities",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "PPCToolboxTests",
        dependencies: [
            "TestSupport",
            "PPCToolbox", "AppleTalkCore", "AFPProtocol", "ClassicMacFormats", "Utilities",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "AppleScriptEngineTests",
        dependencies: [
            "TestSupport", "AppleScriptEngine", "PPCToolbox", "AppleTalkCore", "Utilities",
        ]
    ),
    .testTarget(
        name: "TimeServerTests",
        dependencies: [
            "TimeServer", "AppleTalkCore", "Utilities",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "AfterTalkChatTests",
        dependencies: ["TestSupport", "AfterTalkChat", "AppleTalkCore", "HybridCrypto", "ClassicMacFormats", "Utilities"]
    ),
    .testTarget(
        name: "ARAPServerTests",
        dependencies: [
            "TestSupport",
            "ARAPServer", "AppleTalkRouter", "AppleTalkCore", "AFPProtocol", "MacIPGateway", "Utilities",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "NetBootServerTests",
        dependencies: [
            "TestSupport", "NetBootServer", "AppleTalkCore", "AFPServer", "ClassicMacFormats", "Utilities",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "AppleTalkRouterTests",
        dependencies: [
            "TestSupport",
            "AppleTalkRouter", "AppleTalkCore", "AFPProtocol", "AFPServer", "AFPSession", "Utilities", "Shared",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),
    .testTarget(
        name: "HybridCryptoTests",
        dependencies: [
            "HybridCrypto",
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
        ],
        resources: [.copy("Vectors")]
    ),
    .testTarget(
        name: "AppleTalkP2PTests",
        dependencies: [
            "AfterTalkChat",
            .product(name: "CLibDataChannel", package: "CLibDataChannel", condition: .when(platforms: nonWASI)),
            "TestSupport",
            "HybridCrypto",
            "AppleTalkP2P", "AppleTalkRouter", "AppleTalkCore", "AFPProtocol", "AFPServer", "AFPSession", "ClassicMacFormats", "Utilities", "Shared",
            .product(name: "Logging", package: "swift-log"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOWebSocket", package: "swift-nio", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "AppleNetworkAssistantTests",
        dependencies: [
            "TestSupport",
            "AppleNetworkAssistant",
            "AppleTalkCore",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ]
    ),
    .testTarget(
        name: "TimbuktuProtocolTests",
        dependencies: [
            "TestSupport",
            "TimbuktuProtocol",
            "AppleTalkCore",
            "ClassicMacFormats",
            "Utilities",
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "Logging", package: "swift-log"),
        ]
    ),
    .testTarget(
        name: "RetroProxyTests",
        dependencies: [
            "TestSupport", "RetroProxy", "Utilities",
            .product(name: "SwiftSoup", package: "SwiftSoup", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI)),
        ]
    ),
    .testTarget(
        name: "AfterTalkDaemonTests",
        dependencies: [
            "TestSupport",
            "AfterTalkDaemon",
            "HybridCrypto",
            "AfterTalkClient",
            "AFPProtocol",
            "AFPServer",
            "AFPSession",
            "AppleTalkCore",
            "AppleTalkP2P",
            "AppleNetworkAssistant",
            "PAPProtocol",
            "PPCToolbox",
            "TimbuktuProtocol",
            "RetroProxy",
            "AfterTalkChat",
            "TimeServer",
            "Utilities",
            "Shared",
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOConcurrencyHelpers", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOEmbedded", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOTLS", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: nonWASI)),
            .product(name: "Logging", package: "swift-log"),
        ]
    ),
    // Runs the built `aft` executable, which `swift test` and `swift build --build-tests` build too.
    .testTarget(
        name: "AfterTalkCLITests",
        dependencies: [
            "TestSupport", "AfterTalkCLI", "AfterTalkClient", "AFPProtocol", "AFPServer", "ClassicMacArchives", "ClassicMacFormats", "Utilities",
        ]
    ),
    .testTarget(
        name: "AfterTalkMCPTests",
        dependencies: [
            "TestSupport",
            "AfterTalkMCP",
            "AFPProtocol",
            "AFPServer",
            "AFPSession",
            "AfterTalkClient",
            "AppleTalkCore",
            "AppleTalkRouter",
            "AppleTalkP2P",
            "AppleNetworkAssistant",
            "TimbuktuProtocol",
            "ARAPServer",
            "ClassicMacArchives",
            "MacIPGateway",
            "NetBootServer",
            "PAPProtocol",
            "AirPrintBridge",
            "PPCToolbox",
            "AppleScriptEngine",
            "RetroProxy",
            "AfterTalkChat",
            "TimeServer",
            "ClassicMacFormats",
            "Utilities",
            "Shared",
            .product(name: "MCP", package: "swift-sdk", condition: .when(platforms: nonWASI)),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: nonWASI)),
            .product(name: "Logging", package: "swift-log"),
        ]
    ),
]

var crashReportingDependencies: [Target.Dependency] = [
    "Utilities",
    .product(name: "Logging", package: "swift-log"),
]

#if os(macOS)
packageDependencies.append(
    .package(url: "https://github.com/getsentry/sentry-cocoa", from: "9.38.0")
)
crashReportingDependencies.append(
    .product(name: "Sentry-WithoutUIKitOrAppKit", package: "sentry-cocoa", condition: .when(platforms: [.macOS]))
)
let enableGUI = true
#elseif os(Linux)
packageTargets.append(
    .target(
        name: "CCrashSignalHandler",
        path: "Sources/CCrashSignalHandler",
        publicHeadersPath: "include"
    )
)
crashReportingDependencies.append(.target(name: "CCrashSignalHandler", condition: .when(platforms: [.linux])))
crashReportingDependencies.append(.target(name: "OneShotHTTP", condition: .when(platforms: [.linux])))

let sdl3PkgConfigPaths = [
    "/usr/local/lib/pkgconfig/sdl3.pc",
    "/usr/lib/pkgconfig/sdl3.pc",
    "/usr/lib/aarch64-linux-gnu/pkgconfig/sdl3.pc",
    "/usr/lib/x86_64-linux-gnu/pkgconfig/sdl3.pc",
]
let enableGUI = ProcessInfo.processInfo.environment["AFTERTALK_ENABLE_LINUX_GUI"] == "1"
    || ProcessInfo.processInfo.environment["AFTERTALK_ENABLE_WASM_GUI"] == "1"
    || sdl3PkgConfigPaths.contains { FileManager.default.fileExists(atPath: $0) }
#else
let enableGUI = ProcessInfo.processInfo.environment["AFTERTALK_ENABLE_WASM_GUI"] == "1"
#endif

// Privacy-preserving cross-platform crash reporting (sentry-cocoa on macOS,
// async-signal-safe POSIX signal handler + Sentry Envelope uploader on Linux).
packageTargets.append(
    .target(
        name: "CrashReporting",
        dependencies: crashReportingDependencies
    )
)

/// Mac App Store build flavor (`AFTERTALK_MAC_APP_STORE=1 swift build`): defines the
/// `AFTERTALK_MAC_APP_STORE` compilation condition on every target and never adds Sparkle,
/// so no Sparkle symbols, menu items, or Settings toggles can be linked into a MAS binary.
let isMacAppStoreBuild = ProcessInfo.processInfo.environment["AFTERTALK_MAC_APP_STORE"] == "1"

/// Sparkle 2 (`SPUStandardUpdaterController`) powers in-app updates for the notarized macOS DMG
/// only. Guarded at manifest-evaluation time so Linux SwiftPM builds never fetch or link the
/// Sparkle XCFramework and Mac App Store builds never link it either.
#if os(macOS)
let enableSparkle = !isMacAppStoreBuild
#else
let enableSparkle = false
#endif

if enableGUI {
    packageDependencies.append(.package(path: "Packages/SwiftImGui"))
    var guiDependencies: [Target.Dependency] = [
        "AFPProtocol",
        "AFPServer",
        "AFPSession",
        .target(name: "AFPFuse", condition: .when(platforms: [.linux])),
        "AfterTalkClient",
        "AfterTalkDaemon",
        "AfterTalkMCP",
        "AppleTalkCore",
        "AppleTalkRouter",
        "AppleTalkP2P",
        "AppleNetworkAssistant",
        "TimbuktuProtocol",
        "ClassicMacArchives",
        "ClassicMacFormats",
        "CrashReporting",
        "MacIPGateway",
        "PAPProtocol",
        "PPCToolbox",
        "AppleScriptEngine",
        "TimeServer",
        "AfterTalkChat",
        "ARAPServer",
        "NetBootServer",
        "RetroProxy",
        "Utilities",
        "Shared",
        .product(name: "SwiftImGui", package: "SwiftImGui"),
        .product(name: "Logging", package: "swift-log"),
    ]
    if enableSparkle {
        packageDependencies.append(.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"))
        guiDependencies.append(.product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])))
    }
    let isWasmGUI = ProcessInfo.processInfo.environment["AFTERTALK_ENABLE_WASM_GUI"] == "1"
    var guiExcludes: [String] = [
        "Info.plist",
        "Info-MAS.plist",
        "AfterTalk.entitlements",
        "AfterTalk.debug.entitlements",
        "Resources/AppIcon.icon",
        "Resources/AppIcon.icns",
    ]
    if isWasmGUI {
        guiDependencies.append("HostPolledExecutor")
        // Desktop-only capture harness, native MCP host backend, OS mounts,
        // and native executable entry point are excluded cleanly at the package manifest level
        // rather than wrapping dozens of native files in `#if !os(WASI)`.
        guiExcludes.append(contentsOf: [
            "main.swift",
            "AppState/AppState+Launch.swift",
            "Rendering/AppResources.swift",
            "Utilities/ScreenshotCapture",
            "MCP",
            "Screens/Settings/SettingsMCPTab.swift",
            "Services/MCPBridgeService.swift",
            "Services/MCPBridgeService+Demo.swift",
            "Services/GUIMCPBackend.swift",
            "Services/GUIMCPBackend+GUIBridge.swift",
            "Services/GUIMCPBackend+PacketMonitor.swift",
            "Services/GUIMCPBackend+ServiceActions.swift",
            "Services/GUIMCPBackend+ServiceStatus.swift",
            "Services/GUIMCPBackend+Services.swift",
            "Services/FSKitMountService.swift",
        ])
    }
    packageTargets.append(
        // GUI client (macOS Metal / Linux SDL3 + OpenGL3 / WASI WebGL2)
        .executableTarget(
            name: "AfterTalkGUI",
            dependencies: guiDependencies,
            exclude: guiExcludes,
            resources: [
                .copy("Resources/Icons"),
                .copy("Resources/Fonts"),
            ],
            swiftSettings: [
                .interoperabilityMode(.Cxx),
                .enableExperimentalFeature("Extern"),
            ] + (ProcessInfo.processInfo.environment["AFTERTALK_WASM_LIBC_INCLUDE"].map { inc in
                [SwiftSetting.unsafeFlags(["-Xcc", "-isystem", "-Xcc", inc], .when(platforms: [.wasi]))]
            } ?? []),
            linkerSettings: [
                // Work around Swift C++ interop default-arg thunk duplication on Linux x86_64 ld.gold
                .unsafeFlags(["-Xlinker", "--allow-multiple-definition"], .when(platforms: [.linux])),
                .unsafeFlags(["-Xclang-linker", "-mexec-model=reactor"], .when(platforms: [.wasi])),
            ]
        )
    )
    packageTargets.append(
        .testTarget(
            name: "SwiftImGuiTests",
            dependencies: [
                .product(name: "SwiftImGui", package: "SwiftImGui"),
            ],
            swiftSettings: [
                .interoperabilityMode(.Cxx),
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "--allow-multiple-definition"], .when(platforms: [.linux])),
            ]
        )
    )
    packageTargets.append(
        .testTarget(
            name: "AfterTalkGUITests",
            dependencies: ["TestSupport", "AfterTalkGUI", "ClassicMacArchives", "AFPProtocol", "AppleNetworkAssistant", "AppleTalkCore", "PPCToolbox", "RetroProxy", "TimbuktuProtocol", "ClassicMacFormats", "Utilities", .product(name: "SwiftImGui", package: "SwiftImGui")],
            swiftSettings: [
                .interoperabilityMode(.Cxx),
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "--allow-multiple-definition"], .when(platforms: [.linux])),
            ]
        )
    )
}

#if os(macOS)
// The privileged helper. The one that ships comes from project.yml, which also signs it. This
// target exists for its tests.
packageTargets.append(
    .executableTarget(
        name: "AfterTalkHelper",
        dependencies: [
            "AFPProtocol",
            "AppleTalkCore",
            "CrashReporting",
            "Shared",
            "Utilities",
            .product(name: "Logging", package: "swift-log"),
        ],
        exclude: [
            "Info.plist",
            "AfterTalkHelper.entitlements",
            "com.codebutler.aftertalk.helper.plist",
        ],
        swiftSettings: [.define("SWIFT_LOG_WITHOUT_EVENTS")]
    )
)
packageTargets.append(
    .testTarget(
        name: "AfterTalkHelperTests",
        dependencies: ["TestSupport", "AfterTalkHelper", "AFPProtocol", "AFPServer"]
    )
)
#endif

/// Pure-Swift protocol, codec, and archive libraries hardened with SE-0458
/// strict memory safety (`.strictMemorySafety()`).
let strictMemorySafetyTargets: Set<String> = [
    "Shared",
    "Utilities",
    "ClassicMacFormats",
    "ClassicMacArchives",
    "AFPProtocol",
    "AFPServer",
    "AppleTalkCore",
    "PAPProtocol",
    "AirPrintBridge",
    "AppleNetworkAssistant",
    "TimbuktuProtocol",
    "PPCToolbox",
    "AppleScriptEngine",
    "NetBootServer",
    "MacIPGateway",
    "ARAPServer",
    "AfterTalkChat",
]

/// Targets audited and enabled for SE-0461 (`NonisolatedNonsendingByDefault`).
/// These targets are either purely synchronous (`ClassicMacArchives`) or contain
/// only actor-isolated / lightweight continuation-bridged `async` methods, so
/// inheriting caller isolation cannot block `@MainActor` or cooperative threads.
let nonisolatedNonsendingTargets: Set<String> = [
    "Shared",
    "Utilities",
    "ClassicMacFormats",
    "ClassicMacArchives",
    "RetroProxy",
    "TimeServer",
    "AfterTalkChat",
]

/// Linux GUI Wayland CI optimization (`AFTERTALK_ONLY_GUI_TESTS=1`): omit the non-GUI
/// test targets (which are already compiled and executed in `Build & Test (Linux)`) so
/// `swift test --filter SwiftImGuiTests` does not spend ~4.5 minutes building unrelated
/// test bundles just to run `SwiftImGuiTests`.
if ProcessInfo.processInfo.environment["AFTERTALK_ONLY_GUI_TESTS"] == "1" {
    packageTargets.removeAll {
        $0.type == .test && !["SwiftImGuiTests", "AfterTalkGUITests"].contains($0.name)
    }
}

// Enforce warnings-as-errors (SE-0443) and Swift 6.2 compile-time hardening
// (SE-0409, SE-0444, SE-0335, plus SE-0458 on protocol/parser targets and
// SE-0461 on audited targets) on every AfterTalk Swift target.
for target in packageTargets where target.name != "CCrashSignalHandler" && target.name != "CBigIntMath" {
    var settings: [SwiftSetting] = [
        .treatAllWarnings(as: .error),
        .enableUpcomingFeature("InternalImportsByDefault"),
        .enableUpcomingFeature("MemberImportVisibility"),
        .enableUpcomingFeature("ExistentialAny"),
    ]
    if strictMemorySafetyTargets.contains(target.name) {
        settings.append(.strictMemorySafety())
    }
    if nonisolatedNonsendingTargets.contains(target.name) {
        settings.append(.enableUpcomingFeature("NonisolatedNonsendingByDefault"))
    }
    if isMacAppStoreBuild {
        settings.append(.define("AFTERTALK_MAC_APP_STORE"))
    }
    target.swiftSettings = (target.swiftSettings ?? []) + settings
}

let package = Package(
    name: "AfterTalk",
    platforms: [
        .macOS(.v15),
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
        // Pure-Swift Linux FUSE 3 library for mounting AFP volumes
        .library(
            name: "AFPFuse",
            targets: ["AFPFuse"]
        ),
        // Client services shared by GUI/CLI and automated tests
        .library(
            name: "AfterTalkClient",
            targets: ["AfterTalkClient"]
        ),
        // AppleTalk Core - Transport layer and discovery
        .library(
            name: "AppleTalkCore",
            targets: ["AppleTalkCore"]
        ),
        // Apple Network Assistant (ANA) Admin Client & Screen Sharing
        .library(
            name: "AppleNetworkAssistant",
            targets: ["AppleNetworkAssistant"]
        ),
        // Farallon / Netopia Timbuktu Pro Remote Screen & FlashNotes
        .library(
            name: "TimbuktuProtocol",
            targets: ["TimbuktuProtocol"]
        ),
        // AppleTalk Internet Router
        .library(
            name: "AppleTalkRouter",
            targets: ["AppleTalkRouter"]
        ),
        // Serverless P2P Trusted Peers
        .library(
            name: "AppleTalkP2P",
            targets: ["AppleTalkP2P"]
        ),
        // PAP (Printer Access Protocol) + PostScript DSC 2.0
        .library(
            name: "PAPProtocol",
            targets: ["PAPProtocol"]
        ),
        // AirPrint / IPP 2.0-to-AppleTalk printer bridge
        .library(
            name: "AirPrintBridge",
            targets: ["AirPrintBridge"]
        ),
        // Program Linking / PPC Toolbox (Remote Apple Events over ADSP & eppc://)
        .library(
            name: "PPCToolbox",
            targets: ["PPCToolbox"]
        ),
        // Pure-Swift AppleScript interpreter & syntax highlighter
        .library(
            name: "AppleScriptEngine",
            targets: ["AppleScriptEngine"]
        ),
        // MacIP Gateway (IP over AppleTalk + zero-root userspace NAT)
        .library(
            name: "MacIPGateway",
            targets: ["MacIPGateway"]
        ),
        // Network Time Server (TimeLord ATP + SNTP/NTP)
        .library(
            name: "TimeServer",
            targets: ["TimeServer"]
        ),
        // Chat rooms for classic Macs, in the protocol of GlobalTalk Chat
        .library(
            name: "AfterTalkChat",
            targets: ["AfterTalkChat"]
        ),
        // AppleTalk Remote Access Protocol (ARAP) dial-in & serial server
        .library(
            name: "ARAPServer",
            targets: ["ARAPServer"]
        ),
        // Classic Mac NetBoot Server (TFTP + BSDP ProxyDHCP + NetBoot 1.0 BOOTP)
        .library(
            name: "NetBootServer",
            targets: ["NetBootServer"]
        ),
        // Retro HTTP Proxy & TLS Downgrade Bridge
        .library(
            name: "RetroProxy",
            targets: ["RetroProxy"]
        ),
        // Classic Mac archive, encoding, and HFS disk image support
        .library(
            name: "ClassicMacArchives",
            targets: ["ClassicMacArchives"]
        ),
        // Privacy-preserving cross-platform crash reporting
        .library(
            name: "CrashReporting",
            targets: ["CrashReporting"]
        ),
        // Shared headless daemon supervisor & remote control plane
        .library(
            name: "AfterTalkDaemon",
            targets: ["AfterTalkDaemon"]
        ),
        // Model Context Protocol (MCP) server library
        .library(
            name: "AfterTalkMCP",
            targets: ["AfterTalkMCP"]
        ),
        // AFP CLI client
        .executable(
            name: "aft",
            targets: ["AftProgram"]
        ),
    ],
    dependencies: packageDependencies,
    targets: packageTargets
)

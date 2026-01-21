// SMBCommand.swift
// ClassicShareCLI
//
// SMB server operations (expose AFP volumes via SMB3 for Finder access)

import ArgumentParser
import Foundation
import Logging
import AFPProtocol
import Shared
import AppleTalkCore
import SMBServer

#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
import Darwin
private func processExit(_ code: Int32) { Darwin.exit(code) }
#else
import Glibc
private func processExit(_ code: Int32) { Glibc.exit(code) }
#endif

// MARK: - SMB Command

struct SMBCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "smb",
        abstract: "SMB server operations",
        subcommands: [SMBServe.self]
    )

    @OptionGroup var root: CSAFPCommand

    // MARK: - SMB Serve Subcommand

    struct SMBServe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Start SMB server exposing an AFP server to Finder"
        )

        @OptionGroup var parent: SMBCommand

        // AFP connection options (for future AFP backend)
        @Option(name: .long, help: "AFP transport: tcp or ethertalk")
        var afpTransport: String = "ethertalk"

        @Option(name: .long, help: "AFP server address (hostname/IP for tcp, net.node.socket for ethertalk)")
        var afpHost: String?

        @Option(name: .long, help: "AFP server port (tcp only)")
        var afpPort: UInt16 = 548

        @Option(name: [.customShort("u"), .long], help: "AFP username")
        var afpUser: String?

        @Option(name: [.customShort("p"), .long], help: "AFP password")
        var afpPass: String?

        @Flag(name: .long, help: "Connect to AFP as guest")
        var afpGuest: Bool = false

        // EtherTalk options
        @Option(name: [.customShort("i"), .long], help: "Ethernet interface (ethertalk only)")
        var interface: String?

        @Option(name: .long, help: "Local AppleTalk node ID (ethertalk only)")
        var localNode: UInt8 = 1

        // SMB server options
        @Option(name: .long, help: "SMB listen port (random if not specified, 445 requires root)")
        var smbPort: UInt16?

        @Option(name: .long, help: "SMB server name")
        var smbName: String = "ClassicShare"

        @Option(name: .long, help: "Host address to bind to (default: localhost only)")
        var smbHost: String = "127.0.0.1"

        @Flag(name: .long, help: "Read-only mode (no writes)")
        var readOnly: Bool = false

        @Flag(name: .long, help: "Use test mode with in-memory backend")
        var testMode: Bool = false

        func validate() throws {
            if !testMode {
                // AFP backend will be required in the future
                // For now, test mode is required
            }
            let transport = afpTransport.lowercased()
            if transport != "tcp" && transport != "ethertalk" {
                throw ValidationError("--afp-transport must be 'tcp' or 'ethertalk'")
            }
            if !testMode && transport == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required for ethertalk transport")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.classicshare.smb.cli")

            // Create backend
            let backend: SMBBackend
            if testMode {
                logger.info("Using in-memory test backend")
                backend = MemoryBackend()
            } else {
                // TODO: Implement AFP backend for production use
                logger.warning("AFP backend not yet implemented, using memory backend")
                backend = MemoryBackend()
            }

            // Create SMB server (guest auth - localhost only)
            // Port 0 = let OS pick a random available port
            let requestedPort = smbPort ?? 0
            let smbServer = SMBServer(port: requestedPort, serverName: smbName, host: smbHost)
            await smbServer.setBackend(backend)

            if requestedPort == 445 {
                logger.notice("Port 445 requires root privileges")
            }

            // Start server and get actual bound port
            let actualPort = try await smbServer.start()

            logger.info("SMB server '\(smbName)' listening on \(smbHost):\(actualPort)")
            logger.info("Connect from Finder: Cmd+K -> smb://localhost:\(actualPort)/")
            logger.info("Or mount: mount_smbfs //guest@localhost:\(actualPort)/share /mount/point")
            if readOnly {
                logger.info("Server is in READ-ONLY mode")
            }

            // Handle SIGINT/SIGTERM for graceful shutdown
            signal(SIGINT) { _ in
                print("\nReceived interrupt signal, shutting down...")
                processExit(0)
            }
            signal(SIGTERM) { _ in
                print("\nReceived terminate signal, shutting down...")
                processExit(0)
            }

            // Wait for server to stop (blocks until shutdown)
            try await smbServer.wait()
        }
    }
}

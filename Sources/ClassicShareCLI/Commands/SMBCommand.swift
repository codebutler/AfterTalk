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

        // AFP connection options
        @Option(name: .long, help: "AFP transport: tcp or ethertalk")
        var afpTransport: String = "ethertalk"

        @Option(name: .long, help: "AFP server address (hostname/IP for tcp, net.node.socket for ethertalk)")
        var afpHost: String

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

        @Flag(name: .long, help: "Read-only mode (no writes)")
        var readOnly: Bool = false

        func validate() throws {
            let transport = afpTransport.lowercased()
            if transport != "tcp" && transport != "ethertalk" {
                throw ValidationError("--afp-transport must be 'tcp' or 'ethertalk'")
            }
            if transport == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required for ethertalk transport")
            }
            if !afpGuest && afpUser == nil {
                throw ValidationError("Either --afp-user or --afp-guest is required")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.classicshare.smb.cli")

            let transport = afpTransport.lowercased()

            // Create AFP client
            let afpClient: AFPClient
            if transport == "ethertalk" {
                guard let interfaceName = interface else {
                    logger.error("--interface is required for ethertalk")
                    Self.exit(withError: ExitCode(1))
                }
                let address = try AppleTalkAddressParser.parse(afpHost)
                // Use LocalAppleTalkService for direct BPF access
                let ioFactory: @Sendable () throws -> AppleTalkDatagramIO = {
                    LocalAppleTalkService()
                }
                afpClient = AFPClient(
                    appleTalkInterface: interfaceName,
                    serverSLS: address,
                    localNode: localNode,
                    ioFactory: ioFactory
                )
            } else {
                afpClient = AFPClient(host: afpHost, port: afpPort)
            }

            // Create AFP backend
            let backend = AFPSMBBackend(client: afpClient, readOnly: readOnly)

            // Connect to AFP server
            logger.info("Connecting to AFP server at \(afpHost)...")
            do {
                if afpGuest {
                    try await backend.connect(username: nil, password: nil)
                } else if let username = afpUser {
                    try await backend.connect(username: username, password: afpPass ?? "")
                }
            } catch {
                logger.error("Failed to connect to AFP server: \(error)")
                Self.exit(withError: ExitCode(1))
            }

            // List available shares for user info
            do {
                let shares = try await backend.listShares()
                logger.info("Available AFP volumes: \(shares.map { $0.name }.joined(separator: ", "))")
            } catch {
                logger.warning("Could not list AFP volumes: \(error)")
            }

            // Create and start SMB server (guest auth - localhost only)
            // Port 0 = let OS pick a random available port
            let requestedPort = smbPort ?? 0
            let smbServer = SMBServer(port: requestedPort, serverName: smbName, allowAnonymous: true)
            await smbServer.setBackend(backend)

            if requestedPort == 445 {
                logger.notice("Port 445 requires root privileges")
            }

            // Start server and get actual bound port
            let actualPort = try await smbServer.start()

            logger.info("SMB server '\(smbName)' listening on port \(actualPort)")
            logger.info("Connect from Finder: Cmd+K -> smb://localhost:\(actualPort)/")
            logger.info("Or mount: mount_smbfs //guest@localhost:\(actualPort)/VolumeName /mount/point")
            if readOnly {
                logger.info("Server is in READ-ONLY mode")
            }

            // Handle SIGINT/SIGTERM for graceful shutdown
            signal(SIGINT) { _ in
                print("\nReceived interrupt signal, shutting down...")
                exit(0)
            }
            signal(SIGTERM) { _ in
                print("\nReceived terminate signal, shutting down...")
                exit(0)
            }

            // Wait for server to stop (blocks until shutdown)
            try await smbServer.wait()
        }
    }
}

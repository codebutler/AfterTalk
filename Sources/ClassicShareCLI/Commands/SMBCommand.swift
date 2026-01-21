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
        @Option(name: .long, help: "AFP transport (tcp or ethertalk)")
        var afpTransport: String = "ethertalk"

        @Option(name: .long, help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk)")
        var afpHost: String

        @Option(name: .long, help: "AFP server port (for TCP)")
        var afpPort: UInt16 = 548

        @Option(name: [.customShort("i"), .long], help: "Ethernet interface for EtherTalk")
        var interface: String?

        @Option(name: .long, help: "Local AppleTalk node ID for EtherTalk")
        var localNode: UInt8 = 1

        // Authentication
        @Option(name: [.customShort("u"), .long], help: "AFP username")
        var user: String?

        @Option(name: .long, help: "AFP password")
        var pass: String?

        @Flag(name: .long, help: "Connect as guest")
        var guest: Bool = false

        // SMB server options
        @Option(name: [.customShort("p"), .long], help: "SMB server port (445 requires root)")
        var port: UInt16 = 8445

        @Option(name: .long, help: "SMB server name")
        var serverName: String = "ClassicShare"

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

        @Flag(name: .long, help: "Allow anonymous/guest SMB connections")
        var allowAnonymous: Bool = false

        func validate() throws {
            let transport = afpTransport.lowercased()
            if transport != "tcp" && transport != "ethertalk" {
                throw ValidationError("AFP transport must be 'tcp' or 'ethertalk'")
            }
            if transport == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required for EtherTalk transport")
            }
            if !guest && user == nil {
                throw ValidationError("Either --user or --guest is required")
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
                    logger.error("--interface is required for EtherTalk")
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
                if guest {
                    try await backend.connect(username: nil, password: nil)
                } else if let username = user {
                    try await backend.connect(username: username, password: pass ?? "")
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

            // Create and start SMB server
            let smbServer = SMBServer(port: port, serverName: serverName, allowAnonymous: allowAnonymous)
            await smbServer.setBackend(backend)

            logger.info("Starting SMB server '\(serverName)' on port \(port)...")
            if port == 445 {
                logger.notice("Port 445 requires root privileges")
            }
            logger.info("Connect from Finder: Cmd+K -> smb://localhost\(port != 445 ? ":\(port)" : "")/")
            logger.info("Or mount: mount_smbfs //guest@localhost\(port != 445 ? ":\(port)" : "")/VolumeName /mount/point")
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

            do {
                try await smbServer.run()
            } catch {
                logger.error("SMB server error: \(error)")
                Self.exit(withError: ExitCode(1))
            }
        }
    }
}

// NFSCommand.swift
// ClassicShareCLI
//
// NFS server operations (proxy AFP volumes over NFS)

import ArgumentParser
import Foundation
import Logging
import AFPProtocol
import Shared
import AppleTalkCore
import NFSServer

// MARK: - NFS Command

struct NFSCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "nfs",
        abstract: "NFS server operations",
        subcommands: [NFSServe.self]
    )

    @OptionGroup var root: CSAFPCommand

    // MARK: - NFS Serve Subcommand

    struct NFSServe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Start NFS server proxying to an AFP server"
        )

        @OptionGroup var parent: NFSCommand

        // AFP connection options
        @Option(name: .long, help: "AFP transport (tcp or ethertalk)")
        var afpTransport: String = "tcp"

        @Option(name: .long, help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk)")
        var afpHost: String

        @Option(name: .long, help: "AFP server port (for TCP)")
        var afpPort: UInt16 = 548

        @Option(name: [.customShort("i"), .long], help: "Ethernet interface for EtherTalk")
        var interface: String?

        @Option(name: .long, help: "Local AppleTalk node ID for EtherTalk")
        var localNode: UInt8 = 1

        @Option(name: [.customShort("u"), .long], help: "AFP username")
        var afpUser: String?

        @Option(name: [.customShort("P"), .long], help: "AFP password")
        var afpPass: String?

        @Option(name: .long, help: "AFP volume name to export")
        var afpVolume: String

        // NFS server options
        @Option(name: .long, help: "NFS export path (e.g., /MacVolume)")
        var export: String

        @Option(name: .long, help: "NFS server port (default: 2049)")
        var nfsPort: UInt16 = 2049

        @Option(name: .long, help: "Mount server port (default: 20048)")
        var mountPort: UInt16 = 20048

        @Flag(name: .long, help: "Disable built-in portmapper (use system rpcbind)")
        var noPortmap: Bool = false

        func validate() throws {
            let transport = afpTransport.lowercased()
            if transport != "tcp" && transport != "ethertalk" {
                throw ValidationError("AFP transport must be 'tcp' or 'ethertalk'")
            }
            if transport == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required for EtherTalk transport")
            }
            if !export.hasPrefix("/") {
                throw ValidationError("Export path must start with '/'")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.classicshare.nfs.cli")

            let transport = afpTransport.lowercased()

            // Create AFP client
            let afpClient: AFPClient
            if transport == "ethertalk" {
                guard let interfaceName = interface else {
                    logger.error("--interface is required for EtherTalk")
                    Self.exit(withError: ExitCode(1))
                }
                let address = try AppleTalkAddressParser.parse(afpHost)
                // Use LocalAppleTalkService for direct BPF access (no helper app)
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

            // Create AFP backend volume
            let volume = AFPBackendVolume(
                volumeID: 1,
                exportPath: export,
                client: afpClient,
                volumeName: afpVolume
            )

            logger.info("Connecting to AFP server \(afpHost)...")
            try await volume.connect(username: afpUser, password: afpPass)
            logger.info("Connected to AFP volume '\(afpVolume)'")

            // Create and configure NFS server
            var config = NFSServerConfig()
            config.nfsPort = nfsPort
            config.mountPort = mountPort
            config.enablePortmap = !noPortmap

            let nfsServer = NFSServer(config: config)
            await nfsServer.addVolume(volume)

            logger.info("Starting NFS server...")
            logger.info("Export: \(export) -> AFP:\(afpVolume)")

            do {
                try await nfsServer.run()
            } catch {
                logger.error("NFS server error: \(error)")
                Self.exit(withError: ExitCode(1))
            }
        }
    }
}

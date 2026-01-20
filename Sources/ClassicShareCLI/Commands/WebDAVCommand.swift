// WebDAVCommand.swift
// ClassicShareCLI
//
// WebDAV server operations (proxy AFP volumes over WebDAV)

import ArgumentParser
import Foundation
import Logging
import AFPProtocol
import Shared
import AppleTalkCore
import WebDAVServer

// MARK: - WebDAV Command

struct WebDAVCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "webdav",
        abstract: "WebDAV server operations",
        subcommands: [WebDAVServe.self]
    )

    @OptionGroup var root: CSAFPCommand

    // MARK: - WebDAV Serve Subcommand

    struct WebDAVServe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Start WebDAV server proxying to an AFP server"
        )

        @OptionGroup var parent: WebDAVCommand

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

        @Option(name: .long, help: "AFP volume name to export")
        var afpVolume: String

        // WebDAV server options
        @Option(name: .long, help: "WebDAV URL path (e.g., /Mac7)")
        var path: String = "/"

        @Option(name: [.customShort("p"), .long], help: "WebDAV server port")
        var port: UInt16 = 8080

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

        @Flag(name: .long, help: "Advertise via local-only mDNS (visible in Finder on this Mac)")
        var finder: Bool = false

        func validate() throws {
            let transport = afpTransport.lowercased()
            if transport != "tcp" && transport != "ethertalk" {
                throw ValidationError("AFP transport must be 'tcp' or 'ethertalk'")
            }
            if transport == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required for EtherTalk transport")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.classicshare.webdav.cli")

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

            // Create WebDAV backend (connection deferred until first authenticated request)
            let basePath = path.hasPrefix("/") ? path : "/\(path)"
            let backend = AFPWebDAVBackend(
                client: afpClient,
                volumeName: afpVolume,
                basePath: basePath,
                readOnly: readOnly
            )

            // Create and configure WebDAV server
            var config = WebDAVServerConfig()
            config.port = port

            let webdavServer = WebDAVServer(config: config)
            await webdavServer.setBackend(backend)

            logger.info("Starting WebDAV server (AFP: \(afpHost), volume: \(afpVolume)\(readOnly ? ", read-only" : ""))...")
            logger.info("Connect with: http://<user>:<pass>@localhost:\(port)\(basePath)")
            logger.info("AFP credentials are passed via HTTP Basic Auth")

            // Register local-only mDNS service if --finder flag is set
            var mdnsService: LocalMDNSService?
            if finder {
                // Extract hostname from afpHost (for TCP it's the hostname, for EtherTalk use the address)
                let hostPart: String
                if transport == "ethertalk" {
                    hostPart = afpHost  // AppleTalk address like "65280.226.254"
                } else {
                    // Remove port if present, use just hostname
                    hostPart = afpHost.components(separatedBy: ":").first ?? afpHost
                }
                let mdnsName = "\(hostPart) - \(afpVolume)"
                mdnsService = LocalMDNSService(
                    name: mdnsName,
                    type: "_webdav._tcp",
                    port: port,
                    txtRecord: ["path": basePath]
                )
                do {
                    try mdnsService?.start()
                    logger.info("Finder: Service '\(mdnsName)' advertised locally via mDNS")
                } catch {
                    logger.warning("Failed to register mDNS service: \(error)")
                }
            }

            do {
                try await webdavServer.run()
            } catch {
                logger.error("WebDAV server error: \(error)")
                mdnsService?.stop()
                Self.exit(withError: ExitCode(1))
            }

            mdnsService?.stop()
        }
    }
}

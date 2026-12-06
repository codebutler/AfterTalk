// WebDAVCommand.swift
// AfterTalkCLI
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

    @OptionGroup var root: AFTCommand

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

        // WebDAV server options
        @Option(name: .long, help: "Host address to bind to (default: 127.0.0.1)")
        var host: String = "127.0.0.1"

        @Option(name: [.customShort("p"), .long], help: "WebDAV server port")
        var port: UInt16 = 8080

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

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
            let logger = Logger(label: "com.codebutler.aftertalk.webdav.cli")

            let transportMode = afpTransport.lowercased()
            let factory = try parent.root.globalOptions.makeServiceFactory()

            // Create AFP client
            let afpClient: AFPClient
            if transportMode == "ethertalk" {
                guard let interfaceName = interface else {
                    logger.error("--interface is required for EtherTalk")
                    Self.exit(withError: ExitCode(1))
                }
                let address = try AppleTalkAddressParser.parse(afpHost)
                let networkTransport = NetworkTransport.etherTalk(interface: interfaceName)
                let transport = try factory.createTransport(
                    transport: networkTransport,
                    serverAddress: address,
                    localNode: localNode
                )
                afpClient = AFPClient(transport: transport)
            } else {
                let networkTransport = NetworkTransport.tcp(host: afpHost, port: afpPort)
                let transport = try factory.createTransport(
                    transport: networkTransport,
                    serverAddress: nil,
                    localNode: nil
                )
                afpClient = AFPClient(transport: transport)
            }

            // Create WebDAV backend (connection deferred until first authenticated request)
            let backend = AFPWebDAVBackend(
                client: afpClient,
                readOnly: readOnly
            )

            // Create and configure WebDAV server
            var config = WebDAVServerConfig()
            config.host = host
            config.port = port

            let webdavServer = WebDAVServer(config: config)
            await webdavServer.setBackend(backend)

            logger.info("Starting WebDAV server (AFP: \(afpHost)\(readOnly ? ", read-only" : ""))...")
            logger.info("Connect with: http://<user>:<pass>@localhost:\(port)/")
            logger.info("AFP credentials are passed via HTTP Basic Auth")
            logger.info("All AFP volumes will be available at the WebDAV root")

            do {
                try await webdavServer.run()
            } catch {
                logger.error("WebDAV server error: \(error)")
                Self.exit(withError: ExitCode(1))
            }
        }
    }
}

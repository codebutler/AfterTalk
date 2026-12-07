// SMBCommand.swift
// AfterTalkCLI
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
#else
import Glibc
#endif

// MARK: - SMB Command

struct SMBCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "smb",
        abstract: "SMB server operations",
        subcommands: [SMBServe.self]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - SMB Serve Subcommand

    struct SMBServe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Start SMB server exposing an AFP server to Finder"
        )

        @OptionGroup var parent: SMBCommand

        // AFP connection options (for future AFP backend)
        @Option(name: .long, help: "AFP transport: tcp or ethertalk (auto-detected from host format)")
        var afpTransport: String?

        @Option(name: .long, help: "AFP server address (hostname/IP for tcp, net.node.socket for ethertalk)")
        var afpHost: String?

        @Option(name: .long, help: "AFP server port (tcp only)")
        var afpPort: UInt16 = 548

        @Option(name: [.customShort("u"), .long], help: "AFP username")
        var afpUser: String?

        @Option(name: [.customShort("p"), .long], help: "AFP password (prefer --password-stdin or AFTERTALK_PASSWORD env var)")
        var afpPass: String?

        @Flag(name: .long, help: "Read AFP password from stdin")
        var passwordStdin: Bool = false

        @Flag(name: .long, help: "Connect to AFP as guest")
        var afpGuest: Bool = false

        // EtherTalk options
        @Option(name: [.customShort("i"), .long], help: "Ethernet interface for EtherTalk (default: auto)")
        var interface: String?

        @Option(name: .long, help: "Local AppleTalk node ID (ethertalk only)")
        var localNode: UInt8 = 1

        // SMB server options
        @Option(name: .long, help: "SMB listen port (random if not specified, 445 requires root)")
        var smbPort: UInt16?

        @Option(name: .long, help: "SMB server name")
        var smbName: String = "AfterTalk"

        @Option(name: .long, help: "Host address to bind to (default: localhost only)")
        var smbHost: String = "127.0.0.1"

        @Flag(name: .long, help: "Read-only mode (no writes)")
        var readOnly: Bool = false

        @Flag(name: .long, help: "Use test mode with in-memory backend")
        var testMode: Bool = false

        func validate() throws {
            if let transport = afpTransport?.lowercased() {
                if transport != "tcp" && transport != "ethertalk" {
                    throw ValidationError("--afp-transport must be 'tcp' or 'ethertalk'")
                }
            }
            if !testMode {
                // AFP host is required when not in test mode
                if afpHost == nil {
                    throw ValidationError("--afp-host is required (or use --test-mode for testing)")
                }
                // Interface validation moved to run() since we auto-detect transport there
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.codebutler.aftertalk.smb.cli")

            // Create backend
            let backend: SMBBackend
            if testMode {
                logger.info("Using in-memory test backend")
                backend = MemoryBackend()
            } else {
                guard let host = afpHost else {
                    throw ValidationError("--afp-host is required (or use --test-mode for testing)")
                }

                // Auto-detect transport from host format if not specified
                let transport = afpTransport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)

                // Create AFP client based on transport
                let afpClient: AFPClient

                let factory = try parent.root.globalOptions.makeServiceFactory()

                if transport == "tcp" {
                    logger.info("Connecting to AFP server at \(host):\(afpPort) via TCP")
                    let networkTransport = NetworkTransport.tcp(host: host, port: afpPort)
                    let afpTransport = factory.createTransport(
                        transport: networkTransport,
                        serverAddress: nil,
                        localNode: nil
                    )
                    afpClient = AFPClient(transport: afpTransport)
                } else {
                    // EtherTalk transport - auto-detect interface if not specified
                    let iface = interface ?? NetworkInterfaces.defaultEthernetInterface()

                    // Parse AppleTalk address (net.node.socket format)
                    let address = try AddressParser.parseAddress(host)
                    logger.info("Connecting to AFP server at \(address) via EtherTalk on \(iface)")

                    let networkTransport = NetworkTransport.etherTalk(interface: iface)
                    let afpTransport = factory.createTransport(
                        transport: networkTransport,
                        serverAddress: address,
                        localNode: localNode
                    )
                    afpClient = AFPClient(transport: afpTransport)
                }

                // Create AFP backend and connect
                let afpBackend = AFPBackend(client: afpClient, readOnly: readOnly)

                // Connect with credentials
                if afpGuest {
                    logger.info("Connecting as guest")
                    try await afpBackend.connect(username: nil, password: nil)
                } else if let user = afpUser {
                    let pass: String
                    if passwordStdin {
                        guard let stdinPass = TerminalHelpers.readPasswordFromStdin() else {
                            throw ValidationError("Failed to read AFP password from stdin")
                        }
                        pass = stdinPass
                    } else if let p = afpPass {
                        pass = p
                    } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
                        pass = envPass
                    } else {
                        print("AFP Password for \(user): ", terminator: "")
                        guard let prompted = TerminalHelpers.readPassword() else {
                            return
                        }
                        pass = prompted
                    }
                    logger.info("Connecting as '\(user)'")
                    try await afpBackend.connect(username: user, password: pass)
                } else {
                    logger.info("Connecting as guest (no credentials provided)")
                    try await afpBackend.connect(username: nil, password: nil)
                }

                backend = afpBackend
                logger.info("AFP backend connected successfully")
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

            // Graceful SIGINT/SIGTERM shutdown via DispatchSource (async-signal-safe)
            let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)

            let shutdownLock = NSLock()
            nonisolated(unsafe) var stopping = false
            let shutdown: @Sendable () -> Void = {
                let shouldStop = shutdownLock.withLock {
                    if stopping { return false }
                    stopping = true
                    return true
                }
                guard shouldStop else { return }
                Task {
                    try? await smbServer.stop()
                }
            }
            sigInt.setEventHandler(handler: shutdown)
            sigTerm.setEventHandler(handler: shutdown)
            sigInt.resume()
            sigTerm.resume()

            // Wait for server to stop (blocks until shutdown)
            try await smbServer.wait()

            sigInt.cancel()
            sigTerm.cancel()
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
        }
    }
}

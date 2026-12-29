// PrintCommand.swift
// AfterTalkCLI
//
// AppleTalk & LPR Printing (PAP / LaserWriter / ImageWriter II / ImageWriter LQ /
// HP DeskWriter / Color StyleWriter / RFC 1179 LPR) CLI commands:
// - aft print list / aft print discover
// - aft print status <printer-or-address>
// - aft print send <file> --printer <name-or-address>
// - aft print serve

import ArgumentParser
import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import Shared
import Utilities

struct PrintCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "print",
        abstract: "AppleTalk, LPR & AirPrint Printing (PAP: LaserWriter, ImageWriter II/LQ, DeskWriter, StyleWriter; RFC 1179 LPR; AirPrint/IPP 2.0)",
        subcommands: [List.self, Discover.self, Status.self, Send.self, Utility.self, Serve.self, AirPrint.self, CUPS.self]
    )

    @OptionGroup var root: AFTCommand

    @Option(name: [.short, .long], help: "Ethernet interface (default: system default route)")
    var interface: String?

    @Flag(name: .long, help: "Use zero-privilege LocalTalk over UDP (239.192.76.84:1954)")
    var ltoudp: Bool = false

    @Option(name: .long, help: "LToUDP multicast group[:port] (default: 239.192.76.84:1954)")
    var ltoudpGroup: String?

    @Option(name: .long, help: "AURP tunnel peer host[:port] (default port: 387)")
    var aurp: String?

    @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
    var aurpLocalPort: UInt16 = AURPConstants.defaultPort

    @Option(name: .long, help: "TashTalk USB serial device path (e.g. /dev/cu.usbserial-... or /dev/ttyUSB0)")
    var serialDevice: String?

    @Option(name: .long, help: "Transport: ethertalk, ltoudp, tashtalk, aurp, or lpr (serve only)")
    var transport: String?

    func resolveInterface() -> String {
        if let explicit = interface, !explicit.isEmpty {
            return explicit
        }
        return NetworkInterfaces.defaultEthernetInterface()
    }

    func openDatagramIO(replySocket: UInt8, isServerNode: Bool = false) async throws -> (io: any AppleTalkDatagramIO, interfaceName: String) {
        let resolved: NetworkTransport
        do {
            resolved = try AppleTalkDatagramOpener.resolveTransport(
                interface: interface,
                ltoudp: ltoudp,
                ltoudpGroup: ltoudpGroup,
                aurp: aurp,
                aurpLocalPort: aurpLocalPort,
                serialDevice: serialDevice,
                transport: transport
            )
        } catch {
            throw ValidationError(error.localizedDescription)
        }
        let opened = try await AppleTalkDatagramOpener.open(
            transport: resolved,
            mode: root.globalOptions.mode,
            replySocket: replySocket,
            receiveInterface: root.globalOptions.receiveInterface,
            isServerNode: isServerNode,
            promiscuous: true
        )
        return (opened.io, opened.interface)
    }

    /// Parse one or more repeatable/comma-separated `--type` CLI options into ordered unique ``ClassicPrinterType`` values.
    static func parsePrinterTypes(_ rawValues: [String]) throws -> [ClassicPrinterType] {
        do {
            return try PrintServerServiceConfiguration.parsePrinterTypes(rawValues)
        } catch {
            throw ValidationError(error.localizedDescription)
        }
    }

    /// Resolve either an explicit `net.node.socket` AppleTalk address or a classic AppleTalk
    /// printer NBP name (searching LaserWriter, ImageWriter, LQ, DeskWriter, and Color StyleWriter).
    static func resolvePrinter(
        target: String,
        explicitType: ClassicPrinterType?,
        zone: String,
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?
    ) async throws -> (name: String, address: AppleTalkAddress, printerType: ClassicPrinterType) {
        let searchTypes = explicitType.map { [$0.nbpType] } ?? ClassicPrinterType.allSupportedNBPTypes
        do {
            let resolved = try await PAPPrinterResolver.resolve(
                target: target,
                zone: zone,
                nbpTypes: searchTypes,
                io: io,
                localAddress: localAddress,
                replySocket: replySocket,
                router: router
            )
            let resolvedType = explicitType ?? ClassicPrinterType.from(nbpType: resolved.nbpType) ?? .laserWriter
            return (resolved.name, resolved.address, resolvedType)
        } catch {
            throw ValidationError(error.localizedDescription)
        }
    }

    /// Shared discovery runner for `aft print list` and `aft print discover`.
    static func runDiscovery(
        parent: PrintCommand,
        zone: String,
        timeout: Double,
        typeFilter: [String]
    ) async throws {
        parent.root.globalOptions.configureLogging()

        let allowedTypes: Set<ClassicPrinterType>?
        if typeFilter.isEmpty {
            allowedTypes = nil
        } else {
            allowedTypes = Set(try PrintCommand.parsePrinterTypes(typeFilter))
        }

        let replySocket: UInt8 = 0x22
        let (io, iface) = try await parent.openDatagramIO(replySocket: replySocket)
        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: iface,
                io: io,
                replySocket: replySocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )

            let lookupMs = max(500, Int((timeout * 1000.0).rounded()))
            let lookupNBPType: String = {
                if let allowed = allowedTypes, allowed.count == 1, let only = allowed.first, only.aliasNBPTypes.isEmpty {
                    return only.nbpType
                }
                return "="
            }()

            let allTuples = try await AppleTalkZoneDiscovery.nbpLookup(
                io: io,
                localAddress: localAddr,
                replySocket: replySocket,
                router: discovery.router,
                object: "=",
                type: lookupNBPType,
                zone: zone,
                timeout: .milliseconds(lookupMs),
                retryInterval: .seconds(1)
            )

            let printers = allTuples.filter { tuple in
                guard let kind = ClassicPrinterType.from(nbpType: tuple.type) else { return false }
                if let allowed = allowedTypes {
                    return allowed.contains(kind)
                }
                return true
            }

            if printers.isEmpty {
                print("No AppleTalk printers found.")
                await io.close()
                return
            }

            let client = PAPClient(io: io, localSocket: replySocket)
            for tuple in printers {
                let sls = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                let statusText: String
                if let status = try? await client.getStatus(at: sls) {
                    statusText = status.isEmpty ? "(ready)" : status.sanitizedForDisplay()
                } else {
                    statusText = "(status unavailable)"
                }
                let zoneLabel = tuple.zone == "*" ? "" : "@\(tuple.zone.sanitizedForDisplay())"
                print("\(tuple.object.sanitizedForDisplay()):\(tuple.type.sanitizedForDisplay())\(zoneLabel) (\(sls.network).\(sls.node).\(sls.socket)) — \(statusText)")
            }

            await io.close()
        } catch {
            await io.close()
            throw error
        }
    }

    // MARK: - aft print list

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Discover AppleTalk printers (LaserWriter, ImageWriter, LQ, DeskWriter, StyleWriter) via NBP and query PAP status"
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: .long, help: "AppleTalk zone to browse (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "NBP discovery timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        @Option(name: .long, help: "Filter by printer type: laserwriter, imagewriter, lq, deskwriter, stylewriter (repeatable/comma-separated)")
        var type: [String] = []

        func run() async throws {
            try await PrintCommand.runDiscovery(parent: parent, zone: zone, timeout: timeout, typeFilter: type)
        }
    }

    // MARK: - aft print discover

    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "discover",
            abstract: "Discover AppleTalk printers (LaserWriter, ImageWriter II/LQ, DeskWriter, StyleWriter) via NBP and query live PAP status"
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: .long, help: "AppleTalk zone to browse (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "NBP discovery timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        @Option(name: .long, help: "Filter by printer type: laserwriter, imagewriter, lq, deskwriter, stylewriter (repeatable/comma-separated)")
        var type: [String] = []

        func run() async throws {
            try await PrintCommand.runDiscovery(parent: parent, zone: zone, timeout: timeout, typeFilter: type)
        }
    }

    // MARK: - aft print status

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Query live PAP status from a classic AppleTalk printer"
        )

        @OptionGroup var parent: PrintCommand

        @Argument(help: "Printer name (NBP object or object:Type) or AppleTalk address (net.node.socket)")
        var printer: String

        @Option(name: .long, help: "Printer type hint: laserwriter, imagewriter, lq, deskwriter, stylewriter")
        var type: String?

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
        var zone: String = "*"

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let explicitType: ClassicPrinterType?
            if let rawType = type {
                guard let parsed = ClassicPrinterType.from(cliToken: rawType) else {
                    throw ValidationError("Unknown printer type '\(rawType)'.")
                }
                explicitType = parsed
            } else {
                explicitType = nil
            }

            let replySocket: UInt8 = 0x22
            let (io, iface) = try await parent.openDatagramIO(replySocket: replySocket)
            do {
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )

                let (name, sls, resolvedType) = try await PrintCommand.resolvePrinter(
                    target: printer,
                    explicitType: explicitType,
                    zone: zone,
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router
                )

                let client = PAPClient(io: io, localSocket: replySocket)
                let status = try await client.getStatus(at: sls)
                print("\(name.sanitizedForDisplay()) [\(resolvedType.displayName)] (\(sls.network).\(sls.node).\(sls.socket)): \(status.sanitizedForDisplay())")
                await io.close()
            } catch {
                await io.close()
                throw error
            }
        }
    }

    // MARK: - aft print send

    struct Send: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "send",
            abstract: "Send a PostScript, PDF, image, plain-text, or raw file to a LaserWriter, ImageWriter II/LQ, DeskWriter, or StyleWriter over PAP"
        )

        @OptionGroup var parent: PrintCommand

        @Argument(help: "Path to .ps, .pdf, .txt, image (.png/.jpg/.ppm), or raw printer stream file to print")
        var file: String

        @Option(name: [.short, .long], help: "Printer name (NBP object or object:Type) or AppleTalk address (net.node.socket)")
        var printer: String

        @Option(name: .long, help: "Target printer type override: laserwriter, imagewriter, lq, deskwriter, stylewriter (auto-detected from NBP)")
        var type: String?

        @Flag(name: .long, help: "Enable 4-color CMYK ribbon/ink encoding when printing images to ImageWriter II/LQ or DeskWriter")
        var color: Bool = false

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
        var zone: String = "*"

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let explicitType: ClassicPrinterType?
            if let rawType = type {
                guard let parsed = ClassicPrinterType.from(cliToken: rawType) else {
                    throw ValidationError("Unknown printer type '\(rawType)'. Valid types: laserwriter, imagewriter, lq, deskwriter, stylewriter.")
                }
                explicitType = parsed
            } else {
                explicitType = nil
            }

            let fileURL = URL(fileURLWithPath: file)
            let replySocket: UInt8 = 0x22
            let (io, iface) = try await parent.openDatagramIO(replySocket: replySocket)
            do {
                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )

                let (name, sls, resolvedType) = try await PrintCommand.resolvePrinter(
                    target: printer,
                    explicitType: explicitType,
                    zone: zone,
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router
                )

                let payload = try await PrintOutputBackend.prepareJobAsync(
                    from: fileURL,
                    for: resolvedType,
                    colorMode: color
                )

                print("Sending \(fileURL.lastPathComponent) (\(payload.count) bytes, \(resolvedType.displayName)) to \(name.sanitizedForDisplay()) (\(sls.network).\(sls.node).\(sls.socket))...")

                let client = PAPClient(io: io, localSocket: replySocket)
                try await client.sendJob(
                    payload,
                    to: sls,
                    statusHandler: { status in
                        if !status.isEmpty {
                            print("Printer status: \(status.sanitizedForDisplay())")
                        }
                    },
                    progress: { sent, total in
                        let pct = total > 0 ? Int((Double(sent) / Double(total) * 100.0).rounded()) : 100
                        print("  Sent \(sent)/\(total) bytes (\(pct)%)")
                    }
                )
                print("Print job completed.")
                await io.close()
            } catch {
                await io.close()
                throw error
            }
        }
    }

    // MARK: - aft print serve

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Run one or more virtual Classic AppleTalk printers (LaserWriter, ImageWriter II/LQ, DeskWriter, StyleWriter) and/or RFC 1179 LPR spooler"
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: .long, help: "Base printer name for NBP and LPR status (default: 'AfterTalk LaserWriter' or '<Base> <Type>' for multi-printer)")
        var name: String = PrintServerServiceConfiguration.Defaults.printerName

        @Option(name: .long, help: "Virtual printer type(s): laserwriter, imagewriter, lq, deskwriter, stylewriter, or all (repeatable or comma-separated; default: laserwriter)")
        var type: [String] = []

        @Flag(name: .long, help: "Render authentic green-bar tractor-feed paper background on ImageWriter II / LQ output")
        var greenBar: Bool = PrintServerServiceConfiguration.Defaults.greenBarPaper

        @Option(name: .long, help: "Directory to save received print jobs (default: ~/Downloads/AfterTalk Prints)")
        var outputDir: String?

        @Option(name: .long, help: "Output file format when saving to disk: pdf, png, or raw (overrides --pdf/--no-pdf)")
        var outputFormat: String?

        @Option(name: .long, help: "Forward received print jobs to a local CUPS printer name")
        var cupsPrinter: String?

        @Flag(inversion: .prefixedNo, help: "Convert received jobs to PDF when possible (default: --pdf)")
        var pdf: Bool = true

        @Option(name: .long, help: "AppleTalk zone for NBP registration (default: '*')")
        var zone: String = PrintServerServiceConfiguration.Defaults.zone

        @Option(name: .long, help: "Maximum concurrent PAP print jobs per printer (default: 1)")
        var maxJobs: Int = PrintServerServiceConfiguration.Defaults.maxConcurrentJobs

        @Flag(name: .long, help: "Enable RFC 1179 LPR TCP listener (for Mac OS 8.1-9 Desktop Printer Utility)")
        var lpr: Bool = PrintServerServiceConfiguration.Defaults.enableLPR

        @Flag(name: .long, help: "Serve RFC 1179 LPR over TCP/IP only (disable AppleTalk PAP)")
        var lprOnly: Bool = PrintServerServiceConfiguration.Defaults.lprOnly

        @Option(name: .long, help: "Local bind host for RFC 1179 LPR TCP listener (default: 0.0.0.0)")
        var lprHost: String = PrintServerServiceConfiguration.Defaults.lprBindHost

        @Option(name: .long, help: "TCP port for LPR listener (default: 515; use e.g. 1515 without root)")
        var lprPort: UInt16 = PrintServerServiceConfiguration.Defaults.lprPort

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let isLPROnly = lprOnly || (parent.transport?.lowercased() == "lpr")
            let serviceConfig: PrintServerServiceConfiguration
            do {
                serviceConfig = try PrintServerServiceConfiguration.build(
                    printerName: name,
                    printerTypeTokens: type,
                    zone: zone,
                    maxConcurrentJobs: maxJobs,
                    greenBarPaper: greenBar,
                    enableLPR: lpr,
                    lprOnly: isLPROnly,
                    lprBindHost: lprHost,
                    lprPort: lprPort
                )
            } catch {
                throw ValidationError(error.localizedDescription)
            }
            let processingOptions = serviceConfig.processingOptions

            let outputMode: PrintOutputMode
            let destinationSummary: String
            if let cups = cupsPrinter, !cups.isEmpty {
                outputMode = .cupsPrinter(name: cups)
                destinationSummary = "CUPS printer '\(cups)'"
            } else {
                let dirURL: URL
                if let explicit = outputDir, !explicit.isEmpty {
                    dirURL = URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath)
                } else {
                    dirURL = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent("Downloads")
                        .appendingPathComponent("AfterTalk Prints")
                }
                if let fmt = outputFormat?.lowercased() {
                    switch fmt {
                    case "pdf":
                        outputMode = .savePDF(directory: dirURL)
                        destinationSummary = "PDF folder \(dirURL.path)"
                    case "png":
                        outputMode = .savePNG(directory: dirURL)
                        destinationSummary = "PNG folder \(dirURL.path)"
                    case "raw", "ps", "postscript":
                        outputMode = .saveRaw(directory: dirURL)
                        destinationSummary = "Raw folder \(dirURL.path)"
                    default:
                        throw ValidationError("Unknown --output-format '\(fmt)'. Valid formats: pdf, png, raw.")
                    }
                } else {
                    outputMode = pdf ? .savePDF(directory: dirURL) : .savePostScript(directory: dirURL)
                    destinationSummary = pdf ? "PDF folder \(dirURL.path)" : "Raw/PostScript folder \(dirURL.path)"
                }
            }

            let enableLPR = serviceConfig.enableLPR
            let enablePAP = !serviceConfig.lprOnly

            var papIO: (any AppleTalkDatagramIO)?
            var multiPAPServer: PAPMultiPrinterServer?
            var lprServer: LPRServer?

            do {
                if enableLPR {
                    let lprConfig = serviceConfig.buildLPRConfiguration()
                    let server = LPRServer(
                        configuration: lprConfig,
                        onJobReceived: { job in
                            let title = job.title
                            let from = job.userHostDisplay
                            let queue = job.effectiveQueue
                            do {
                                let result = try await PrintOutputBackend.processAsync(job: job, mode: outputMode)
                                print("Received LPR job '\(title.sanitizedForDisplay())' (\(job.data.count) bytes, queue: \(queue.sanitizedForDisplay())) from \(from.sanitizedForDisplay()) -> \(result.detail)")
                            } catch {
                                print("Failed to save LPR job '\(title.sanitizedForDisplay())' from \(from.sanitizedForDisplay()): \(error)")
                            }
                            fflush(nil)
                        }
                    )
                    let boundPort = try await server.start()
                    lprServer = server
                    let hostHint = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
                    print("LPR (RFC 1179) virtual print server '\(serviceConfig.printerName.sanitizedForDisplay())' listening on \(hostHint):\(boundPort) (bind \(lprConfig.bindHost))")
                }

                if enablePAP {
                    let configs = serviceConfig.buildPAPConfigurations()

                    let firstSocket = configs.first?.slsSocket ?? PAPConstants.defaultSLSSocket
                    let (io, iface) = try await parent.openDatagramIO(replySocket: firstSocket, isServerNode: true)
                    papIO = io

                    let server = PAPMultiPrinterServer(
                        io: io,
                        interface: iface,
                        ownsIO: false,
                        configurations: configs,
                        onJobReceived: { job in
                            let title = job.metadata.title ?? "\(job.printerType.displayName) Job"
                            let from = "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                            do {
                                let result = try await PrintOutputBackend.processAsync(
                                    job: job,
                                    mode: outputMode,
                                    options: processingOptions
                                )
                                print("Received \(job.printerType.displayName) PAP job '\(title.sanitizedForDisplay())' (\(job.data.count) bytes) from \(from) -> \(result.detail)")
                            } catch {
                                print("Failed to save \(job.printerType.displayName) PAP job '\(title.sanitizedForDisplay())' from \(from): \(error)")
                            }
                            fflush(nil)
                        }
                    )
                    let boundList = try await server.start()
                    multiPAPServer = server
                    for bound in boundList {
                        print("Virtual \(bound.printerType.displayName) '\(bound.printerName.sanitizedForDisplay()):\(bound.nbpType)@\(serviceConfig.zone.sanitizedForDisplay())' listening on \(bound.address.network).\(bound.address.node).\(bound.address.socket) (\(iface))")
                    }
                    if serviceConfig.greenBarPaper && (serviceConfig.printerTypes.contains(.imageWriterII) || serviceConfig.printerTypes.contains(.imageWriterLQ)) {
                        print("ImageWriter tractor-feed green-bar paper styling enabled.")
                    }
                }

                print("Output: \(destinationSummary)")
                print("Press Ctrl+C to stop.")
                fflush(nil)

                let activePAP = multiPAPServer
                let activeIO = papIO
                let activeLPR = lprServer

                // Wait until cancelled (SIGINT/SIGTERM) while emitting a 24-hour anonymous heartbeat
                await CLIServerTelemetry.withHeartbeat {
                    await withTaskCancellationHandler {
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(1))
                        }
                    } onCancel: {
                        Task {
                            await activeLPR?.stop()
                            await activePAP?.stop()
                            await activeIO?.close()
                        }
                    }
                }

                await lprServer?.stop()
                await multiPAPServer?.stop()
                await papIO?.close()
            } catch {
                await lprServer?.stop()
                await multiPAPServer?.stop()
                await papIO?.close()
                throw error
            }
        }
    }

    // MARK: - aft print cups

    struct CUPS: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cups",
            abstract: "List available local CUPS printer queues (for use with `aft print serve --cups-printer`)"
        )

        @OptionGroup var parent: PrintCommand

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let printers = await PrintOutputBackend.listCUPSPrintersAsync()
            if printers.isEmpty {
                print("No local CUPS printers found.")
                return
            }
            for printer in printers {
                print(printer)
            }
        }
    }
}

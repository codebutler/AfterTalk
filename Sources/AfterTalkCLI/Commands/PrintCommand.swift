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
        abstract: "AppleTalk, LPR & AirPrint Printing (LaserWriter, ImageWriter II/LQ, DeskWriter, EPSON Stylus, Color StyleWriter 4100/4500/6500, StyleWriters and LaserWriters 300 shared by a Mac; RFC 1179 LPR; AirPrint/IPP 2.0)",
        subcommands: [List.self, Discover.self, Status.self, Send.self, Utility.self, Serve.self, AirPrint.self, CUPS.self]
    )

    @OptionGroup var root: AFTCommand

    @OptionGroup var link: AppleTalkLinkOptions

    @Option(name: .long, help: "Transport: ethertalk, ltoudp, tashtalk, aurp, or lpr (serve only)")
    var transport: String?

    /// Opens the chosen network for as long as `body` runs.
    func withClient<T>(replySocket: UInt8 = 0x22, _ body: (AppleTalkClient) async throws -> T) async throws -> T {
        try await withAppleTalkClient(
            transport: link.resolve(transport: transport),
            mode: root.globalOptions.mode,
            replySocket: replySocket,
            receiveInterface: root.globalOptions.receiveInterface,
            body
        )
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
        client: AppleTalkClient
    ) async throws -> (name: String, address: AppleTalkAddress, printerType: ClassicPrinterType) {
        let searchTypes = explicitType?.allNBPTypes ?? ClassicPrinterType.allSupportedNBPTypes
        do {
            let resolved = try await PAPPrinterResolver.resolve(
                target: target,
                zone: zone,
                nbpTypes: searchTypes,
                io: client.io,
                localAddress: client.address,
                replySocket: client.socket,
                router: client.router
            )
            let resolvedType = explicitType ?? ClassicPrinterType.from(nbpType: resolved.nbpType) ?? .laserWriter
            return (resolved.name, resolved.address, resolvedType)
        } catch {
            throw ValidationError(error.localizedDescription)
        }
    }

    /// A bare address usually bypasses discovery. SC 880 commands require the NBP
    /// object (§4.7), so even a numeric target has a confirmed interface.
    static func resolvePrinter(
        target: String, explicitType: ClassicPrinterType?, zone: String, clients: [AppleTalkClient]
    ) async throws -> (name: String, address: AppleTalkAddress, printerType: ClassicPrinterType, interface: String) {
        let isAddress = (try? AddressParser.parseAddress(target)) != nil
        return try await withThrowingTaskGroup { group in
            for client in clients {
                group.addTask {
                    let found = try await resolvePrinter(target: target, explicitType: explicitType, zone: zone, client: client)
                    let verified = !isAddress || found.printerType == .epsonShared
                    return (found.name, found.address, found.printerType, verified ? client.interface : "")
                }
            }
            var problem: any Error = ValidationError("No AppleTalk network can be used.")
            while let result = await group.nextResult() {
                switch result {
                case .success(let found):
                    group.cancelAll()
                    return found
                case .failure(let error): problem = error
                }
            }
            throw problem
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

        try await parent.withClient { client in
            let lookupMs = wholeMilliseconds(seconds: timeout, atLeast: 0.5)
            let lookupNBPType: String = {
                if let allowed = allowedTypes, allowed.count == 1, let only = allowed.first, only.aliasNBPTypes.isEmpty {
                    return only.nbpType
                }
                return "="
            }()

            let allTuples = try await client.lookUp(
                type: lookupNBPType,
                zone: zone,
                timeout: .milliseconds(lookupMs)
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
                return
            }

            for tuple in printers {
                let sls = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                let statusText: String
                if let driver = PrinterDrivers.driver(forNBPType: tuple.type) {
                    if let status = try? await driver.status(of: sls, over: PrinterLink(client, object: tuple.object)).text {
                        statusText = status.isEmpty ? "(ready)" : status.sanitizedForDisplay()
                    } else {
                        statusText = "(status unavailable)"
                    }
                } else {
                    statusText = "(only for Macs with its driver)"
                }
                let zoneLabel = tuple.zone == "*" ? "" : "@\(tuple.zone.sanitizedForDisplay())"
                print("\(tuple.object.sanitizedForDisplay()):\(tuple.type.sanitizedForDisplay())\(zoneLabel) (\(sls.network).\(sls.node).\(sls.socket)) — \(statusText)")
            }
        }
    }

    // MARK: - aft print list

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Discover AppleTalk printers (LaserWriter, ImageWriter, LQ, DeskWriter, EPSON Stylus, StyleWriter) via NBP and query PAP status"
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: .long, help: "AppleTalk zone to browse (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "NBP discovery timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        @Option(name: .long, help: "Filter by printer type: laserwriter, imagewriter, lq, deskwriter, epson, sc880, bjc4550, csw4500, csw6500, stylewriter, lw300 (repeatable/comma-separated)")
        var type: [String] = []

        func run() async throws {
            try await PrintCommand.runDiscovery(parent: parent, zone: zone, timeout: timeout, typeFilter: type)
        }
    }

    // MARK: - aft print discover

    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "discover",
            abstract: "Discover AppleTalk printers (LaserWriter, ImageWriter II/LQ, DeskWriter, EPSON Stylus, StyleWriter) via NBP and query live PAP status"
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: .long, help: "AppleTalk zone to browse (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "NBP discovery timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        @Option(name: .long, help: "Filter by printer type: laserwriter, imagewriter, lq, deskwriter, epson, sc880, bjc4550, csw4500, csw6500, stylewriter, lw300 (repeatable/comma-separated)")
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

        @Option(name: .long, help: "Printer type hint: laserwriter, imagewriter, lq, deskwriter, epson, sc880, bjc4550, csw4500, csw6500, stylewriter, lw300")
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

            try await parent.withClient { client in
                let (name, sls, resolvedType) = try await PrintCommand.resolvePrinter(
                    target: printer,
                    explicitType: explicitType,
                    zone: zone,
                    client: client
                )

                let status = try await PrinterDrivers.driver(for: resolvedType).status(of: sls, over: PrinterLink(client, object: name)).text
                print("\(name.sanitizedForDisplay()) [\(resolvedType.displayName)] (\(sls.network).\(sls.node).\(sls.socket)): \(status.sanitizedForDisplay())")
            }
        }
    }

    // MARK: - aft print send

    struct Send: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "send",
            abstract: "Send a PostScript, PDF, image, plain-text, or raw file to a LaserWriter, ImageWriter II/LQ, DeskWriter, EPSON Stylus, Color StyleWriter 4100, 4500 or 6500, or a Mac-shared StyleWriter, LaserWriter 300, EPSON SC 880 or Canon BJC-4550 (PostScript and PDF only to a LaserWriter)"
        )

        @OptionGroup var parent: PrintCommand

        @Argument(help: "Path to .ps, .pdf, .txt, image (.png/.ppm, on macOS also .jpg/.gif/.tiff/.bmp), or raw printer stream file to print")
        var file: String

        @Option(name: [.short, .long], help: "Printer name (NBP object or object:Type) or AppleTalk address (net.node.socket)")
        var printer: String

        @Option(name: .long, help: "Target printer type override: laserwriter, imagewriter, lq, deskwriter, stylewriter, epson, sc880, bjc4550, csw4500, csw6500, lw300 (auto-detected from NBP)")
        var type: String?

        @Flag(name: .long, help: "Print images in color on a color LaserWriter, an ImageWriter II/LQ with a color ribbon, a DeskWriter, an EPSON Stylus or a Color StyleWriter")
        var color: Bool = false

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
        var zone: String = "*"

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let explicitType: ClassicPrinterType?
            if let rawType = type {
                guard let parsed = ClassicPrinterType.from(cliToken: rawType) else {
                    throw ValidationError("Unknown printer type '\(rawType)'. Valid types: laserwriter, imagewriter, lq, deskwriter, stylewriter, epson, sc880, bjc4550, csw4500, csw6500, lw300.")
                }
                explicitType = parsed
            } else {
                explicitType = nil
            }

            let fileURL = URL(fileURLWithPath: file)
            try await parent.withClient { client in
                let (name, sls, resolvedType) = try await PrintCommand.resolvePrinter(
                    target: printer,
                    explicitType: explicitType,
                    zone: zone,
                    client: client
                )

                let driver = try PrinterDrivers.driver(for: resolvedType)
                let payload = try await driver.makeJob(from: fileURL, for: resolvedType, color: color)

                print("Sending \(fileURL.lastPathComponent) (\(payload.count) bytes, \(resolvedType.displayName)) to \(name.sanitizedForDisplay()) (\(sls.network).\(sls.node).\(sls.socket))...")

                try await driver.send(
                    payload,
                    to: sls,
                    over: PrinterLink(client, object: name),
                    status: { status in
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

        @Option(name: .long, help: "Base printer name for NBP and LPR status (default: '<computer name> LaserWriter' or '<Base> <Type>' for multi-printer)")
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

            let (outputMode, destinationSummary) = try resolveOutput()

            let enableLPR = serviceConfig.enableLPR
            let enablePAP = !serviceConfig.lprOnly

            let shutdown = ShutdownSignal()
            var printers: PrinterServers?
            var lprServer: LPRServer?

            do {
                if enableLPR {
                    lprServer = try await startLPR(serviceConfig, outputMode: outputMode)
                }

                if enablePAP {
                    let configs = serviceConfig.buildPAPConfigurations()

                    for config in configs {
                        print("Virtual \(config.printerType.displayName) '\(config.printerName.sanitizedForDisplay()):\(config.nbpType)@\(serviceConfig.zone.sanitizedForDisplay())'")
                    }

                    let servers = try makePrinterServers(
                        configs, outputMode: outputMode, processingOptions: processingOptions
                    )
                    printers = servers
                    try await servers.start()
                    ServedNetworks.printProblems(await servers.snapshot().networks)
                    if serviceConfig.greenBarPaper && (serviceConfig.printerTypes.contains(.imageWriterII) || serviceConfig.printerTypes.contains(.imageWriterLQ)) {
                        print("ImageWriter tractor-feed green-bar paper styling enabled.")
                    }
                }

                print("Output: \(destinationSummary)")
                print("Press Ctrl+C to stop.")
                fflush(nil)

                await CLIServerTelemetry.withHeartbeat {
                    await shutdown.wait()
                }

                await lprServer?.stop()
                await printers?.stop()
            } catch {
                await lprServer?.stop()
                await printers?.stop()
                throw error
            }
        }

        /// Where print jobs go, and how to say so.
        private func resolveOutput() throws -> (mode: PrintOutputMode, summary: String) {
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
            return (outputMode, destinationSummary)
        }

        private func startLPR(
            _ serviceConfig: PrintServerServiceConfiguration,
            outputMode: PrintOutputMode
        ) async throws -> LPRServer {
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
                        print("Could not save LPR job '\(title.sanitizedForDisplay())' from \(from.sanitizedForDisplay()): \(error)")
                    }
                    fflush(nil)
                }
            )
            let boundPort = try await server.start()
            let hostHint = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
            print("LPR (RFC 1179) virtual print server '\(serviceConfig.printerName.sanitizedForDisplay())' listening on \(hostHint):\(boundPort) (bind \(lprConfig.bindHost))")
            return server
        }

        private func makePrinterServers(
            _ configs: [PAPServerConfiguration],
            outputMode: PrintOutputMode,
            processingOptions: PrintProcessingOptions
        ) throws -> PrinterServers {
            PrinterServers(
                on: try parent.root.globalOptions.networks(parent.link, transport: parent.transport),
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
                        print("Could not save \(job.printerType.displayName) PAP job '\(title.sanitizedForDisplay())' from \(from): \(error)")
                    }
                    fflush(nil)
                },
                onEvent: { event in
                    switch event {
                    case .started(let interface, let server):
                        guard let address = await server.listeningPrinters.first?.address else { return }
                        ServedNetworks.printStarted(
                            at: AppleTalkAddress(network: address.network, node: address.node, socket: 0), interface: interface
                        )
                    case .stopped(let interface): ServedNetworks.printStopped(interface: interface)
                    case .failed: break
                    }
                }
            )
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

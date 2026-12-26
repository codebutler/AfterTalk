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
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import Shared

struct PrintCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "print",
        abstract: "AppleTalk & LPR Printing (PAP: LaserWriter, ImageWriter II/LQ, DeskWriter, StyleWriter; RFC 1179 LPR)",
        subcommands: [List.self, Discover.self, Status.self, Send.self, Serve.self]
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

    func openDatagramIO(replySocket: UInt8, isServerNode: Bool = false) async throws -> (io: AppleTalkDatagramIO, interfaceName: String) {
        let iface: String
        let io: AppleTalkDatagramIO
        var isEtherTalk = false

        if let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) {
            iface = AURPConstants.interfaceString(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: aurpLocalPort
            )
            io = AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: aurpLocalPort
            )
        } else if serialDevice != nil
                    || transport?.lowercased() == "tashtalk"
                    || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
            let rawDev = serialDevice ?? interface ?? SerialPortDiscovery.availableDevices().first?.path ?? ""
            let devPath = TashTalkConstants.parseSpec(rawDev) ?? rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !devPath.isEmpty else {
                throw ValidationError("--serial-device <path> (or --interface /dev/cu.usbserial-...) is required for --transport tashtalk.")
            }
            iface = TashTalkConstants.interfaceString(device: devPath)
            io = TashTalkService(devicePath: devPath, isServerNode: isServerNode)
        } else if ltoudp || ltoudpGroup != nil || transport?.lowercased() == "ltoudp" {
            let parsed = ltoudpGroup.flatMap { LToUDPConstants.parseSpec($0) }
            let group = parsed?.group ?? LToUDPConstants.defaultMulticastGroup
            let port = parsed?.port ?? LToUDPConstants.defaultPort
            iface = LToUDPConstants.interfaceString(group: group, port: port)
            io = LToUDPService(group: group, port: port, isServerNode: isServerNode)
        } else {
            isEtherTalk = true
            iface = resolveInterface()
            #if os(macOS)
            if root.globalOptions.mode == .xpc {
                io = XPCDDPDatagramIO(socket: replySocket)
            } else {
                io = LocalAppleTalkService()
            }
            #else
            io = LocalAppleTalkService()
            #endif
        }

        let spec = (isEtherTalk && root.globalOptions.receiveInterface != nil)
            ? "\(iface),\(root.globalOptions.receiveInterface!)"
            : iface
        try await io.open(interface: spec, promiscuous: true)
        return (io, iface)
    }

    /// Parse one or more repeatable/comma-separated `--type` CLI options into ordered unique ``ClassicPrinterType`` values.
    static func parsePrinterTypes(_ rawValues: [String]) throws -> [ClassicPrinterType] {
        guard !rawValues.isEmpty else { return [.laserWriter] }
        var seen: Set<ClassicPrinterType> = []
        var result: [ClassicPrinterType] = []
        for entry in rawValues {
            for token in entry.split(separator: ",") {
                let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if trimmed.lowercased() == "all" {
                    for t in ClassicPrinterType.allCases where seen.insert(t).inserted {
                        result.append(t)
                    }
                    continue
                }
                guard let parsed = ClassicPrinterType.from(cliToken: trimmed) else {
                    throw ValidationError(
                        "Unknown printer type '\(trimmed)'. Valid types: laserwriter, imagewriter, lq, deskwriter, stylewriter (or 'all')."
                    )
                }
                if seen.insert(parsed).inserted {
                    result.append(parsed)
                }
            }
        }
        return result.isEmpty ? [.laserWriter] : result
    }

    /// Resolve either an explicit `net.node.socket` AppleTalk address or a classic AppleTalk
    /// printer NBP name (searching LaserWriter, ImageWriter, LQ, DeskWriter, and Color StyleWriter).
    static func resolvePrinter(
        target: String,
        explicitType: ClassicPrinterType?,
        zone: String,
        io: AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?
    ) async throws -> (name: String, address: AppleTalkAddress, printerType: ClassicPrinterType) {
        if let addr = try? AppleTalkAddressParser.parse(target) {
            return ("\(addr.network).\(addr.node).\(addr.socket)", addr, explicitType ?? .laserWriter)
        }

        // Parse optional "object:Type@zone" syntax
        var objectName = target
        var effectiveZone = zone
        var explicitNBPType: String? = explicitType?.nbpType
        if let atIdx = objectName.lastIndex(of: "@") {
            let z = String(objectName[objectName.index(after: atIdx)...])
            if !z.isEmpty { effectiveZone = z }
            objectName = String(objectName[..<atIdx])
        }
        if let colonIdx = objectName.firstIndex(of: ":") {
            let t = String(objectName[objectName.index(after: colonIdx)...])
            if !t.isEmpty { explicitNBPType = t }
            objectName = String(objectName[..<colonIdx])
        }
        if objectName.isEmpty { objectName = "=" }

        let searchTypes: [String]
        if let explicitNBP = explicitNBPType {
            searchTypes = [explicitNBP]
        } else {
            searchTypes = ClassicPrinterType.allSupportedNBPTypes
        }

        // When searching across all printer types, use NBP wildcard type "=" and filter matches
        // so one lookup round finds any classic printer immediately.
        let lookupType = searchTypes.count == 1 ? searchTypes[0] : "="
        let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
            io: io,
            localAddress: localAddress,
            replySocket: replySocket,
            router: router,
            object: objectName,
            type: lookupType,
            zone: effectiveZone,
            timeout: .seconds(3),
            retryInterval: .seconds(1)
        )

        let matching = tuples.filter { tuple in
            if searchTypes.count == 1 {
                return tuple.type.caseInsensitiveCompare(searchTypes[0]) == .orderedSame
            }
            return ClassicPrinterType.from(nbpType: tuple.type) != nil
        }

        guard let match = matching.first else {
            let typeLabel = explicitNBPType ?? "AppleTalk"
            throw ValidationError("No \(typeLabel) printer matching '\(target)' found in zone '\(effectiveZone)'.")
        }
        let addr = AppleTalkAddress(network: match.network, node: match.node, socket: match.socket)
        let resolvedType = explicitType ?? ClassicPrinterType.from(nbpType: match.type) ?? .laserWriter
        return (match.object, addr, resolvedType)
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

                let payload = try PrintOutputBackend.prepareJob(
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
        var name: String = "AfterTalk LaserWriter"

        @Option(name: .long, help: "Virtual printer type(s): laserwriter, imagewriter, lq, deskwriter, stylewriter, or all (repeatable or comma-separated; default: laserwriter)")
        var type: [String] = []

        @Flag(name: .long, help: "Render authentic green-bar tractor-feed paper background on ImageWriter II / LQ output")
        var greenBar: Bool = false

        @Option(name: .long, help: "Directory to save received print jobs (default: ~/Downloads/AfterTalk Prints)")
        var outputDir: String?

        @Option(name: .long, help: "Output file format when saving to disk: pdf, png, or raw (overrides --pdf/--no-pdf)")
        var outputFormat: String?

        @Option(name: .long, help: "Forward received print jobs to a local CUPS printer name")
        var cupsPrinter: String?

        @Flag(inversion: .prefixedNo, help: "Convert received jobs to PDF when possible (default: --pdf)")
        var pdf: Bool = true

        @Option(name: .long, help: "AppleTalk zone for NBP registration (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "Maximum concurrent PAP print jobs per printer (default: 1)")
        var maxJobs: Int = 1

        @Flag(name: .long, help: "Enable RFC 1179 LPR TCP listener (for Mac OS 8.1-9 Desktop Printer Utility)")
        var lpr: Bool = false

        @Flag(name: .long, help: "Serve RFC 1179 LPR over TCP/IP only (disable AppleTalk PAP)")
        var lprOnly: Bool = false

        @Option(name: .long, help: "TCP port for LPR listener (default: 515; use e.g. 1515 without root)")
        var lprPort: UInt16 = LPRConstants.defaultPort

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let printerTypes = try PrintCommand.parsePrinterTypes(type)
            let processingOptions = PrintProcessingOptions(greenBarPaper: greenBar)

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

            let isLPROnly = lprOnly || (parent.transport?.lowercased() == "lpr")
            let enableLPR = lpr || isLPROnly
            let enablePAP = !isLPROnly

            var papIO: AppleTalkDatagramIO?
            var multiPAPServer: PAPMultiPrinterServer?
            var lprServer: LPRServer?

            do {
                if enableLPR {
                    let lprConfig = LPRServerConfiguration(
                        printerName: name,
                        port: lprPort
                    )
                    let server = LPRServer(
                        configuration: lprConfig,
                        onJobReceived: { job in
                            let title = job.title
                            let from = job.userHostDisplay
                            let queue = job.effectiveQueue
                            do {
                                let result = try PrintOutputBackend.process(job: job, mode: outputMode)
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
                    print("LPR (RFC 1179) virtual print server '\(name.sanitizedForDisplay())' listening on \(hostHint):\(boundPort)")
                }

                if enablePAP {
                    let configs: [PAPServerConfiguration] = printerTypes.map { pType in
                        let effectiveName: String
                        if printerTypes.count == 1 && (pType == .laserWriter || name != "AfterTalk LaserWriter") {
                            effectiveName = name
                        } else {
                            effectiveName = pType.derivedPrinterName(fromBaseName: name)
                        }
                        return PAPServerConfiguration(
                            printerName: effectiveName,
                            printerType: pType,
                            zone: zone,
                            maxConcurrentJobs: max(1, maxJobs)
                        )
                    }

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
                                let result = try PrintOutputBackend.process(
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
                        print("Virtual \(bound.printerType.displayName) '\(bound.printerName.sanitizedForDisplay()):\(bound.nbpType)@\(zone.sanitizedForDisplay())' listening on \(bound.address.network).\(bound.address.node).\(bound.address.socket) (\(iface))")
                    }
                    if greenBar && (printerTypes.contains(.imageWriterII) || printerTypes.contains(.imageWriterLQ)) {
                        print("ImageWriter tractor-feed green-bar paper styling enabled.")
                    }
                }

                print("Output: \(destinationSummary)")
                print("Press Ctrl+C to stop.")
                fflush(nil)

                let activePAP = multiPAPServer
                let activeIO = papIO
                let activeLPR = lprServer

                // Wait until cancelled (SIGINT/SIGTERM)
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
}

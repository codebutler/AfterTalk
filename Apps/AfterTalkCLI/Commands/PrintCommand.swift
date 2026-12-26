// PrintCommand.swift
// AfterTalkCLI
//
// AppleTalk Printing (PAP / LaserWriter) CLI commands:
// - aft print list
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
        abstract: "AppleTalk & LPR Printing (PAP / LaserWriter / RFC 1179) operations",
        subcommands: [List.self, Status.self, Send.self, Serve.self]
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

    /// Resolve either an explicit `net.node.socket` AppleTalk address or a LaserWriter NBP name.
    static func resolvePrinter(
        target: String,
        zone: String,
        io: AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?
    ) async throws -> (name: String, address: AppleTalkAddress) {
        if let addr = try? AppleTalkAddressParser.parse(target) {
            return ("\(addr.network).\(addr.node).\(addr.socket)", addr)
        }

        // Strip optional ":LaserWriter" or "@zone" suffixes if the user supplied them
        var objectName = target
        var effectiveZone = zone
        if let atIdx = objectName.lastIndex(of: "@") {
            let z = String(objectName[objectName.index(after: atIdx)...])
            if !z.isEmpty { effectiveZone = z }
            objectName = String(objectName[..<atIdx])
        }
        if let colonIdx = objectName.firstIndex(of: ":") {
            objectName = String(objectName[..<colonIdx])
        }
        if objectName.isEmpty { objectName = "=" }

        let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
            io: io,
            localAddress: localAddress,
            replySocket: replySocket,
            router: router,
            object: objectName,
            type: PAPConstants.nbpType,
            zone: effectiveZone,
            timeout: .seconds(3),
            retryInterval: .seconds(1)
        )

        guard let match = tuples.first else {
            throw ValidationError("No LaserWriter printer matching '\(target)' found in zone '\(effectiveZone)'.")
        }
        let addr = AppleTalkAddress(network: match.network, node: match.node, socket: match.socket)
        return (match.object, addr)
    }

    // MARK: - aft print list

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Discover LaserWriter printers via NBP and query live PAP status"
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: .long, help: "AppleTalk zone to browse (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "NBP discovery timeout in seconds (default: 3.0)")
        var timeout: Double = 3.0

        func run() async throws {
            parent.root.globalOptions.configureLogging()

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
                let printers = try await AppleTalkZoneDiscovery.nbpLookup(
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router,
                    object: "=",
                    type: PAPConstants.nbpType,
                    zone: zone,
                    timeout: .milliseconds(lookupMs),
                    retryInterval: .seconds(1)
                )

                if printers.isEmpty {
                    print("No LaserWriter printers found.")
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
                    print("\(tuple.object.sanitizedForDisplay())\(zoneLabel) (\(sls.network).\(sls.node).\(sls.socket)) — \(statusText)")
                }

                await io.close()
            } catch {
                await io.close()
                throw error
            }
        }
    }

    // MARK: - aft print status

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Query live PAP status from a LaserWriter printer"
        )

        @OptionGroup var parent: PrintCommand

        @Argument(help: "Printer name (NBP object) or AppleTalk address (net.node.socket)")
        var printer: String

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
        var zone: String = "*"

        func run() async throws {
            parent.root.globalOptions.configureLogging()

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

                let (name, sls) = try await PrintCommand.resolvePrinter(
                    target: printer,
                    zone: zone,
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router
                )

                let client = PAPClient(io: io, localSocket: replySocket)
                let status = try await client.getStatus(at: sls)
                print("\(name.sanitizedForDisplay()) (\(sls.network).\(sls.node).\(sls.socket)): \(status.sanitizedForDisplay())")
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
            abstract: "Send a PostScript, PDF, or plain-text file to a LaserWriter over PAP"
        )

        @OptionGroup var parent: PrintCommand

        @Argument(help: "Path to .ps, .pdf, or .txt file to print")
        var file: String

        @Option(name: [.short, .long], help: "Printer name (NBP object) or AppleTalk address (net.node.socket)")
        var printer: String

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: '*')")
        var zone: String = "*"

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let fileURL = URL(fileURLWithPath: file)
            let postScriptData = try PrintOutputBackend.preparePostScript(from: fileURL)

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

                let (name, sls) = try await PrintCommand.resolvePrinter(
                    target: printer,
                    zone: zone,
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router
                )

                print("Sending \(fileURL.lastPathComponent) (\(postScriptData.count) bytes) to \(name.sanitizedForDisplay()) (\(sls.network).\(sls.node).\(sls.socket))...")

                let client = PAPClient(io: io, localSocket: replySocket)
                try await client.sendJob(
                    postScriptData,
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
            abstract: "Run a virtual PostScript LaserWriter (PAP and/or RFC 1179 LPR spooler) for Classic Macs"
        )

        @OptionGroup var parent: PrintCommand

        @Option(name: .long, help: "Printer name for NBP and LPR status (default: 'AfterTalk LaserWriter')")
        var name: String = "AfterTalk LaserWriter"

        @Option(name: .long, help: "Directory to save received print jobs (default: ~/Downloads/AfterTalk Prints)")
        var outputDir: String?

        @Option(name: .long, help: "Forward received print jobs to a local CUPS printer name")
        var cupsPrinter: String?

        @Flag(inversion: .prefixedNo, help: "Convert received PostScript to PDF when possible (default: --pdf)")
        var pdf: Bool = true

        @Option(name: .long, help: "AppleTalk zone for NBP registration (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "Maximum concurrent PAP print jobs (default: 1)")
        var maxJobs: Int = 1

        @Flag(name: .long, help: "Enable RFC 1179 LPR TCP listener (for Mac OS 8.1-9 Desktop Printer Utility)")
        var lpr: Bool = false

        @Flag(name: .long, help: "Serve RFC 1179 LPR over TCP/IP only (disable AppleTalk PAP)")
        var lprOnly: Bool = false

        @Option(name: .long, help: "TCP port for LPR listener (default: 515; use e.g. 1515 without root)")
        var lprPort: UInt16 = LPRConstants.defaultPort

        func run() async throws {
            parent.root.globalOptions.configureLogging()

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
                outputMode = pdf ? .savePDF(directory: dirURL) : .savePostScript(directory: dirURL)
                destinationSummary = pdf ? "PDF folder \(dirURL.path)" : "PostScript folder \(dirURL.path)"
            }

            let isLPROnly = lprOnly || (parent.transport?.lowercased() == "lpr")
            let enableLPR = lpr || isLPROnly
            let enablePAP = !isLPROnly

            var papIO: AppleTalkDatagramIO?
            var papServer: PAPServer?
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
                    let config = PAPServerConfiguration(
                        printerName: name,
                        zone: zone,
                        maxConcurrentJobs: max(1, maxJobs)
                    )
                    let (io, iface) = try await parent.openDatagramIO(replySocket: config.slsSocket, isServerNode: true)
                    papIO = io
                    let server = PAPServer(
                        io: io,
                        interface: iface,
                        ownsIO: false,
                        configuration: config,
                        onJobReceived: { job in
                            let title = job.metadata.title ?? "Untitled"
                            let from = "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                            do {
                                let result = try PrintOutputBackend.process(job: job, mode: outputMode)
                                print("Received PAP job '\(title.sanitizedForDisplay())' (\(job.data.count) bytes) from \(from) -> \(result.detail)")
                            } catch {
                                print("Failed to save PAP job '\(title.sanitizedForDisplay())' from \(from): \(error)")
                            }
                            fflush(nil)
                        }
                    )
                    let sls = try await server.start()
                    papServer = server
                    print("Virtual LaserWriter '\(name.sanitizedForDisplay()):\(PAPConstants.nbpType)@\(zone.sanitizedForDisplay())' listening on \(sls.network).\(sls.node).\(sls.socket) (\(iface))")
                }

                print("Output: \(destinationSummary)")
                print("Press Ctrl+C to stop.")
                fflush(nil)

                let activePAP = papServer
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
                await papServer?.stop()
                await papIO?.close()
            } catch {
                await lprServer?.stop()
                await papServer?.stop()
                await papIO?.close()
                throw error
            }
        }
    }
}

// PrintAirPrintCommand.swift
// AfterTalkCLI
//
// `aft print airprint` CLI subcommand exposing discovered or explicitly targeted
// Classic AppleTalk printers (LaserWriter, ImageWriter II/LQ, DeskWriter, StyleWriter)
// as native AirPrint / IPP 2.0 printers over HTTP/1.1 + Bonjour (`_ipp._tcp` +
// `_universal._sub._ipp._tcp`).

import ArgumentParser
import Foundation
import AFPSession
import AirPrintBridge
import AppleTalkCore
import PAPProtocol
import Shared
import Utilities

extension PrintCommand {
    /// `aft print airprint` — AirPrint / IPP 2.0-to-AppleTalk printer bridge.
    struct AirPrint: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "airprint",
            abstract: "Share Classic AppleTalk printers to iOS, iPadOS, and macOS via AirPrint / IPP 2.0",
            subcommands: [Start.self, List.self],
            defaultSubcommand: Start.self
        )

        // MARK: - aft print airprint [start]

        struct Start: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "start",
                abstract: "Start the AirPrint / IPP 2.0 bridge and advertise selected AppleTalk printers over Bonjour"
            )

            @OptionGroup var parent: PrintCommand

            @Option(name: [.short, .long], help: "AppleTalk printer NBP name (object or object:Type) or net.node.socket to share (repeatable)")
            var printer: [String] = []

            @Flag(name: .long, help: "Auto-discover and share all Classic AppleTalk printers found via NBP")
            var all: Bool = false

            @Option(name: .long, help: "Printer type hint or discovery filter: laserwriter, imagewriter, lq, deskwriter, stylewriter")
            var type: [String] = []

            @Option(name: .long, help: "Custom AirPrint display name (used when sharing a single --printer)")
            var name: String?

            @Flag(inversion: .prefixedNo, help: "Force color capability advertisement (default: auto per printer type)")
            var color: Bool?

            @Option(name: .long, help: "Local bind host for the IPP 2.0 HTTP listener (default: 0.0.0.0)")
            var bind: String = AirPrintBridgeConfiguration.Defaults.bindHost

            @Option(name: .long, help: "Local TCP port for the IPP 2.0 HTTP listener (default: 8631; 0 for ephemeral)")
            var port: UInt16 = AirPrintBridgeConfiguration.Defaults.port

            @Flag(inversion: .prefixedNo, help: "Advertise bridged printers via Bonjour _ipp._tcp + _universal._sub._ipp._tcp (default: --bonjour)")
            var bonjour: Bool = AirPrintBridgeConfiguration.Defaults.enableBonjour

            @Option(name: .long, help: "AppleTalk zone for NBP discovery/lookup (default: '*')")
            var zone: String = AirPrintBridgeConfiguration.Defaults.zone

            @Option(name: .long, help: "NBP discovery timeout in seconds when using --all (default: 3.0)")
            var timeout: Double = 3.0

            func run() async throws {
                parent.root.globalOptions.configureLogging()

                let parsedTypes: [ClassicPrinterType] = type.isEmpty
                    ? []
                    : try PrintCommand.parsePrinterTypes(type)

                let replySocket: UInt8 = 0x24
                let (io, iface) = try await parent.openDatagramIO(replySocket: replySocket)

                var bridge: AirPrintBridge?
                do {
                    var bridgedPrinters: [AirPrintBridgedPrinterConfig] = []

                    if all || printer.isEmpty {
                        let typeFilter: Set<ClassicPrinterType>? = parsedTypes.isEmpty ? nil : Set(parsedTypes)
                        let lookupMs = max(500, Int((timeout * 1000.0).rounded()))
                        print("Discovering AppleTalk printers in zone '\(zone.sanitizedForDisplay())' on \(iface)...")
                        fflush(nil)
                        let discovered = try await AirPrintBridge.discoverAppleTalkPrinters(
                            io: io,
                            interface: iface,
                            zone: zone,
                            replySocket: replySocket,
                            timeout: .milliseconds(lookupMs),
                            typeFilter: typeFilter
                        )
                        for var item in discovered {
                            if let forcedColor = color {
                                item.colorSupported = forcedColor
                            }
                            bridgedPrinters.append(item)
                        }
                    }

                    if !printer.isEmpty {
                        let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                            interface: iface,
                            io: io,
                            replySocket: replySocket,
                            fetchZoneList: false,
                            probeTimeout: .milliseconds(350)
                        )
                        let explicitType = parsedTypes.count == 1 ? parsedTypes[0] : nil
                        for (idx, target) in printer.enumerated() {
                            let resolved = try await PrintCommand.resolvePrinter(
                                target: target,
                                explicitType: explicitType,
                                zone: zone,
                                io: io,
                                localAddress: localAddr,
                                replySocket: replySocket,
                                router: discovery.router
                            )
                            let display = (printer.count == 1 && idx == 0)
                                ? (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? name! : resolved.name)
                                : resolved.name
                            bridgedPrinters.append(AirPrintBridgedPrinterConfig(
                                displayName: display,
                                appleTalkTarget: target,
                                printerType: resolved.printerType,
                                zone: zone,
                                address: "\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)",
                                colorSupported: color,
                                enabled: true
                            ))
                        }
                    }

                    guard !bridgedPrinters.isEmpty else {
                        await io.close()
                        throw ValidationError("No AppleTalk printers found to share. Pass --printer <name-or-address> or ensure a printer is reachable on \(iface).")
                    }

                    let config = try AirPrintBridgeConfiguration.build(
                        bindHost: bind,
                        port: port,
                        enableBonjour: bonjour,
                        zone: zone,
                        printers: bridgedPrinters
                    )

                    let activeBridge = AirPrintBridge(
                        configuration: config,
                        io: io,
                        interface: iface,
                        ownsIO: false,
                        replySocket: replySocket,
                        onJobEvent: { event in
                            let stateLabel: String
                            switch event.state {
                            case .processing: stateLabel = "Printing"
                            case .completed: stateLabel = "Completed"
                            case .canceled: stateLabel = "Canceled"
                            case .aborted: stateLabel = "Failed"
                            default: stateLabel = "Queued"
                            }
                            print("AirPrint job #\(event.jobID) '\(event.jobName.sanitizedForDisplay())' [\(stateLabel)] from \(event.requestingUser.sanitizedForDisplay()) -> \(event.printerName.sanitizedForDisplay()): \(event.detail.sanitizedForDisplay())")
                            fflush(nil)
                        }
                    )
                    bridge = activeBridge

                    let shutdown = ShutdownSignal()
                    let boundPort = try await activeBridge.start()
                    let advertisedHost = await activeBridge.advertisedHost

                    print("AirPrint / IPP 2.0 bridge listening on \(bind):\(boundPort) (Bonjour: \(bonjour ? "_ipp._tcp + _universal._sub._ipp._tcp" : "off"))")
                    for p in config.activePrinters {
                        let addrStr = p.address.isEmpty ? p.appleTalkTarget : "\(p.appleTalkTarget) (\(p.address))"
                        print("  • \(p.displayName.sanitizedForDisplay()) [\(p.printerType.displayName)\(p.colorSupported ? ", Color" : ", Mono")] -> ipp://\(advertisedHost):\(boundPort)/\(p.resourcePath)  (AppleTalk: \(addrStr.sanitizedForDisplay()))")
                    }
                    print("Press Ctrl+C to stop.")
                    fflush(nil)

                    await CLIServerTelemetry.withHeartbeat {
                        await shutdown.wait()
                    }

                    let unprinted = await activeBridge.unprintedJobCount()
                    if unprinted > 0 {
                        print("Printing \(unprinted) accepted job\(unprinted == 1 ? "" : "s") before stopping. Press Ctrl+C again to discard \(unprinted == 1 ? "it" : "them").")
                        fflush(nil)
                    }
                    await activeBridge.finishAcceptedJobs()
                    await activeBridge.stop()
                    await io.close()
                } catch {
                    await bridge?.stop()
                    await io.close()
                    throw error
                }
            }
        }

        // MARK: - aft print airprint list

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "list",
                abstract: "Discover AppleTalk printers and display their AirPrint IPP URIs and Bonjour TXT records"
            )

            @OptionGroup var parent: PrintCommand

            @Option(name: .long, help: "AppleTalk zone to browse (default: '*')")
            var zone: String = AirPrintBridgeConfiguration.Defaults.zone

            @Option(name: .long, help: "NBP discovery timeout in seconds (default: 3.0)")
            var timeout: Double = 3.0

            @Option(name: .long, help: "Filter by printer type: laserwriter, imagewriter, lq, deskwriter, stylewriter")
            var type: [String] = []

            @Option(name: .long, help: "Port used when formatting preview IPP/admin URLs (default: 8631)")
            var port: UInt16 = AirPrintBridgeConfiguration.Defaults.port

            func run() async throws {
                parent.root.globalOptions.configureLogging()

                let typeFilter: Set<ClassicPrinterType>? = type.isEmpty
                    ? nil
                    : Set(try PrintCommand.parsePrinterTypes(type))

                let replySocket: UInt8 = 0x24
                let (io, iface) = try await parent.openDatagramIO(replySocket: replySocket)
                do {
                    let lookupMs = max(500, Int((timeout * 1000.0).rounded()))
                    let printers = try await AirPrintBridge.discoverAppleTalkPrinters(
                        io: io,
                        interface: iface,
                        zone: zone,
                        replySocket: replySocket,
                        timeout: .milliseconds(lookupMs),
                        typeFilter: typeFilter
                    )
                    await io.close()

                    if printers.isEmpty {
                        print("No AppleTalk printers found.")
                        return
                    }

                    let host = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
                    for p in printers {
                        let txt = AirPrintAdvertisement.txtRecords(for: p, host: host, port: port)
                        let txtSummary = txt.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                        print("\(p.displayName.sanitizedForDisplay()) [\(p.printerType.displayName)] (\(p.address))")
                        print("  IPP URI:  ipp://\(host):\(port)/\(p.resourcePath)")
                        print("  Bonjour:  \(AirPrintAdvertisement.serviceType) (subtype \(AirPrintAdvertisement.airPrintSubtype))")
                        print("  TXT:      \(txtSummary)")
                    }
                } catch {
                    await io.close()
                    throw error
                }
            }
        }
    }
}

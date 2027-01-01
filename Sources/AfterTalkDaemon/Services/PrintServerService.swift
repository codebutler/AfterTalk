// PrintServerService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import AppleTalkCore
import Foundation
import Logging
import PAPProtocol

/// The virtual printers, over AppleTalk (PAP) and TCP (LPR).
final class PrintServerService: ManagedService {
    static let kind = DaemonServiceKind.printServer
    static let otherNames = ["print", "lpr"]
    private static let logger = Logger(label: "com.codebutler.aftertalk.daemon.print")

    let id: String
    let restartSettings: [String: DaemonValue]
    private let config: PrintServerServiceConfiguration
    private let outputMode: String
    private let jobs: DaemonPrintJobRecorder
    /// The printers on the local AppleTalk network. Nil without PAP.
    private let boundPrinters: [PAPBoundPrinter]?
    /// Whether the printers are for trusted peers only, without a local AppleTalk network.
    private let isPeersOnly: Bool
    private let lprPort: UInt16?

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parsePrintServer(start.config, kind: start.name)
        let config = parsed.serviceConfig
        let mode = parsed.outputMode
        let jobs = DaemonPrintJobRecorder()
        id = start.id
        self.config = config
        self.jobs = jobs
        outputMode = parsed.outputModeName
        // `lpr` and `print_server` are one kind with different defaults, so a restart needs the
        // choice that was made.
        restartSettings = ["enable_pap": .bool(parsed.enablePAP), "enable_lpr": .bool(config.enableLPR)]

        let printers = parsed.enablePAP ? config.buildPAPConfigurations() : []
        isPeersOnly = parsed.transportSpec?.isPeersOnly ?? false
        if printers.isEmpty {
            boundPrinters = nil
        } else {
            let options = config.processingOptions
            let receive: @Sendable (PAPReceivedJob) async -> Void = { job in
                let title = job.metadata.title ?? "Untitled"
                let source = "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                let detail: String
                do {
                    detail = try await PrintOutputBackend.processAsync(job: job, mode: mode, options: options).detail
                } catch {
                    detail = "Failed: \(error)"
                    Self.logger.error("Print job \(title.debugDescription) from \(source) failed: \(error)")
                }
                jobs.record(title: title, source: source, byteCount: job.data.count, outputDetail: detail)
            }
            if isPeersOnly {
                // The printers start later, with the peers' service. A name that they can't have is an
                // error now, as it is on a local network.
                guard AppleTalkNameCodec.fitsNameField(config.zone) else {
                    throw DaemonError.invalidArgument("The zone '\(config.zone)' is too long for an AppleTalk name.")
                }
                boundPrinters = []
            } else {
                let transport = try (parsed.transportSpec ?? DaemonTransportSpec()).resolveNetworkTransport(
                    defaultInterface: start.defaultInterface,
                    defaultTransportType: start.defaultTransportType
                ).transport
                let runtimeMode: RuntimeMode = start.options.useXPC ? .xpc : .standalone
                let server: PAPMultiPrinterServer
                if let makePerSocketIO = try AppleTalkDatagramOpener.makePerSocketServerIOFactory(
                    transport: transport,
                    mode: runtimeMode
                ), let iface = transport.appleTalkInterface {
                    server = PAPMultiPrinterServer(
                        interface: iface,
                        configurations: printers,
                        makeIO: makePerSocketIO,
                        onJobReceived: receive
                    )
                } else {
                    let network = try await start.openAppleTalk(
                        parsed.transportSpec, socket: printers[0].slsSocket, isServerNode: true, parts: &parts
                    )
                    server = PAPMultiPrinterServer(
                        io: network.io, interface: network.interface, ownsIO: false,
                        configurations: printers, onJobReceived: receive
                    )
                }
                parts.add { await server.stop() }
                boundPrinters = try await server.start()
            }
            let node = start.peers.node
            let peers = Task {
                await PAPMultiPrinterServer.servePeers(through: node, configurations: printers, onJobReceived: receive)
            }
            parts.add {
                peers.cancel()
                await peers.value
            }
        }

        if config.enableLPR {
            let server = LPRServer(configuration: config.buildLPRConfiguration()) { job in
                let detail: String
                do {
                    detail = try await PrintOutputBackend.processAsync(job: job, mode: mode).detail
                } catch {
                    detail = "Failed: \(error)"
                    Self.logger.error("LPR print job failed: \(error)")
                }
                jobs.record(title: job.metadata.title ?? "LPR Job", source: "LPR", byteCount: job.data.count, outputDetail: detail)
            }
            parts.add { await server.stop() }
            lprPort = try await server.start()
        } else {
            lprPort = nil
        }
    }

    static func macPorts(in config: [String: DaemonValue]) -> [UInt16] {
        let lpr = config["lpr"]?.objectValue
        guard lpr?["enabled"]?.boolValue ?? config["enable_lpr"]?.boolValue ?? false,
              let port: UInt16 = try? DaemonServiceConfigParser.optionalInteger(
                DaemonServiceConfigParser.firstSet(lpr?["port"], config["lpr_port"]), "lpr_port"
              ) else { return [] }
        return [port]
    }

    var macPorts: [UInt16] { get async { lprPort.map { [$0] } ?? [] } }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodePrintServerSnapshot(
            config: config,
            outputMode: outputMode,
            boundPrinters: boundPrinters,
            isPeersOnly: isPeersOnly,
            lprPort: lprPort,
            jobs: jobs.list(),
            serviceID: id
        )
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        guard action.name == "list_jobs" else { return nil }
        return answer(["jobs": DaemonValue.fromEncodable(jobs.list())])
    }
}

#endif

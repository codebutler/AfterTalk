// GUIMCPBackend+ServiceStatus.swift
// AfterTalkGUI
//
// `service_status` for the services of the app. The daemon's encoders write it, so a service has the
// same status whether the app or the daemon runs it.

import AfterTalkChat
import AFPServer
import ARAPServer
import AfterTalkClient
import AfterTalkDaemon
import AfterTalkMCP
import AirPrintBridge
import AppleTalkRouter
import Foundation
import MCP
import MacIPGateway
import NetBootServer
import PAPProtocol
import RetroProxy
import TimeServer

extension GUIMCPBackend {
    func serviceStatus(serviceID: String) async throws -> Value {
        guard let guiID = resolveGUIServiceID(serviceID), let appState,
              let service = await appServices().first(where: { $0.id == guiID }) else {
            return try await standalone.serviceStatus(serviceID: serviceID)
        }
        let status = await Self.status(of: guiID, in: appState)
        var fields = status?.toMCPValue().objectValue ?? [:]
        fields["service_id"] = .string(serviceID)
        fields["gui_service_id"] = .string(guiID)
        fields["kind"] = .string(service.kind)
        fields["managed_by"] = .string("gui")
        fields["is_running"] = .bool(service.running)
        return .object(fields)
    }

    /// What the daemon would answer for this service, `nil` while it is off.
    @MainActor
    private static func status(of guiID: String, in appState: AppState) async -> DaemonValue? {
        switch guiID {
        case "gui:file_sharing":
            guard let server = appState.fileSharingService.serverCore else { return nil }
            let volumes = await server.activeVolumes()
            var config = await server.config
            config.loginMessage = await server.loginMessage
            return DaemonServiceSnapshots.encodeAFPServerSnapshot(
                config: DaemonServiceSnapshots.encodeAFPServerConfig(
                    config, boundTCPPort: await server.boundTCPPort, volumes: volumes
                ),
                networks: await server.servedNetworks(),
                volumes: volumes,
                sessions: await server.sessions(),
                serviceID: guiID
            )
        case "gui:print_sharing":
            let service = appState.printSharingService
            guard service.isRunning else { return nil }
            return DaemonServiceSnapshots.encodePrintServerSnapshot(
                config: PrintServerServiceConfiguration(
                    printerName: service.printerName,
                    printerTypes: service.enabledPrinterTypes,
                    zone: service.zone,
                    greenBarPaper: service.imageWriterGreenBar,
                    enableLPR: service.enableLPR,
                    lprBindHost: service.lprBindHost
                ),
                outputMode: service.outputModeName,
                appleTalk: await service.livePrinters?(),
                lprPort: service.boundLPRPort > 0 ? service.boundLPRPort : nil,
                jobs: service.classicPrintJobs,
                serviceID: guiID
            )
        case "gui:airprint_bridge":
            guard let bridge = appState.printSharingService.airPrintBridge else { return nil }
            return DaemonServiceSnapshots.encodeAirPrintSnapshot(await bridge.snapshot(), serviceID: guiID)
        case "gui:router":
            guard let router = appState.routerService.activeRouter else { return nil }
            return DaemonServiceSnapshots.encodeRouterSnapshot(await router.snapshot(), serviceID: guiID)
        case "gui:macip":
            guard let snapshot = appState.macIPGatewayService.liveSnapshot else { return nil }
            return DaemonServiceSnapshots.encodeMacIPSnapshot(await snapshot(), serviceID: guiID)
        case "gui:time_server":
            let service = appState.timeServerService
            guard service.isRunning else { return nil }
            return DaemonServiceSnapshots.encodeTimeServerSnapshot(
                timeLord: await service.timeLordSnapshot?(),
                sntp: await service.sntpServer?.snapshot(),
                serviceID: guiID
            )
        case "gui:chat":
            guard let server = appState.chatRoomService.server else { return nil }
            return DaemonServiceSnapshots.encodeChatSnapshot(await server.snapshot(), serviceID: guiID)
        case "gui:netboot":
            guard let coordinator = appState.netBootService.activeCoordinator else { return nil }
            return DaemonServiceSnapshots.encodeNetBootSnapshot(
                await coordinator.snapshot(), config: await coordinator.configuration, serviceID: guiID
            )
        case "gui:retro_proxy":
            let service = appState.retroProxyService
            var http: (config: RetroHTTPProxyConfiguration, stats: RetroHTTPProxyStats)?
            if let server = service.httpServer { http = (await server.configuration, await server.stats()) }
            return DaemonServiceSnapshots.encodeRetroProxySnapshot(
                http: http,
                tls: await service.tlsServer?.stats(),
                log: service.logBuffer.snapshot(),
                serviceID: guiID
            )
        case "gui:arap":
            guard let server = appState.arapService.activeServer else { return nil }
            return DaemonServiceSnapshots.encodeARAPSnapshot(await server.snapshot(), serviceID: guiID)
        case "gui:packet_monitor":
            return DaemonServiceSnapshots.encodePacketBuffer(appState.packetMonitor.bufferSnapshot)
        case "gui:backup":
            return DaemonServiceSnapshots.encodeBackupSnapshot(
                await appState.backupService.manager.snapshot(), serviceID: guiID
            )
        default:
            return nil
        }
    }
}

extension PrintSharingService {
    /// The name of the output setting in `service_start` and `service_status`.
    fileprivate var outputModeName: String {
        switch PrintDestinationKind(rawValue: destinationKind) ?? .savePDF {
        case .savePDF: "pdf"
        case .savePNG: "png"
        case .savePostScript: "postscript"
        case .cupsPrinter: "cups"
        }
    }

    /// The jobs that classic Macs printed, the newest first. Jobs from AirPrint belong to the bridge.
    var classicPrintJobs: [DaemonPrintJobRecorder.Entry] {
        receivedJobs.filter { $0.transport != .airPrint }.map {
            DaemonPrintJobRecorder.Entry(
                id: $0.id.uuidString,
                title: $0.title,
                source: $0.fromAddress,
                byteCount: $0.byteCount,
                outputDetail: $0.detail,
                receivedAt: $0.receivedAt
            )
        }
    }
}

// PrintSharingService+MCP.swift
// AfterTalkGUI

import AfterTalkDaemon
import AfterTalkMCP
import Foundation
import MCP
import PAPProtocol

extension PrintSharingService: MCPService {
    var mcpName: String { "print_sharing" }
    var mcpKind: String { "print_server" }
    var otherMCPKinds: [String] { ["print", "lpr"] }

    func mcpStatus() async -> DaemonValue? {
        guard isRunning else { return nil }
        return DaemonServiceSnapshots.encodePrintServerSnapshot(
            config: PrintServerServiceConfiguration(
                printerName: printerName,
                printerTypes: enabledPrinterTypes,
                zone: zone,
                greenBarPaper: imageWriterGreenBar,
                enableLPR: enableLPR,
                lprBindHost: lprBindHost
            ),
            outputMode: outputModeName,
            appleTalk: await livePrinters?(),
            lprPort: boundLPRPort > 0 ? boundLPRPort : nil,
            jobs: classicPrintJobs,
            serviceID: mcpID
        )
    }

    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? {
        guard call.action == "list_jobs" else { return nil }
        let answer: DaemonValue = [
            "service_id": .string(call.serviceID), "jobs": DaemonValue.fromEncodable(await classicPrintJobs),
        ]
        return answer.toMCPValue()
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

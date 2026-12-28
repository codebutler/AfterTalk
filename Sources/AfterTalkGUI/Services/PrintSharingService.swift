// PrintSharingService.swift
// AfterTalkGUI
//
// In-app Virtual Classic AppleTalk Printers (PAP: LaserWriter, ImageWriter II,
// ImageWriter LQ, HP DeskWriter, Color StyleWriter/GrayShare + optional RFC 1179 LPR)
// service. Hosts one or more virtual printers simultaneously on distinct ATP/PAP
// sockets and routes received jobs through `PrintOutputBackend` (PDF, PNG, Raw/PS, or CUPS).

import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import Shared
import SwiftImGui

enum PrintJobTransport: String, Equatable {
    case pap = "PAP"
    case lpr = "LPR"
}

struct ReceivedPrintJobRecord: Identifiable, Equatable {
    let id: UUID
    let title: String
    let fromAddress: String
    let byteCount: Int
    let receivedAt: Date
    let format: String
    let detail: String
    let outputPath: String?
    let transport: PrintJobTransport
    let printerType: ClassicPrinterType
    let userHost: String?
    let queue: String?

    init(
        id: UUID,
        title: String,
        fromAddress: String,
        byteCount: Int,
        receivedAt: Date,
        format: String,
        detail: String,
        outputPath: String?,
        transport: PrintJobTransport = .pap,
        printerType: ClassicPrinterType = .laserWriter,
        userHost: String? = nil,
        queue: String? = nil
    ) {
        self.id = id
        self.title = title
        self.fromAddress = fromAddress
        self.byteCount = byteCount
        self.receivedAt = receivedAt
        self.format = format
        self.detail = detail
        self.outputPath = outputPath
        self.transport = transport
        self.printerType = printerType
        self.userHost = userHost
        self.queue = queue
    }
}

enum PrintDestinationKind: Int32, CaseIterable {
    case savePDF = 0
    case savePNG = 1
    case savePostScript = 2
    case cupsPrinter = 3

    var label: String {
        switch self {
        case .savePDF: return "Save as PDF"
        case .savePNG: return "Save as PNG"
        case .savePostScript: return "Save as Raw / PostScript"
        case .cupsPrinter: return "Forward to CUPS Printer"
        }
    }
}

private struct PersistedPrintSharingConfig: Codable {
    var printerName: String
    var selectedInterface: String
    var destinationKind: Int32
    var outputDirectory: String
    var cupsPrinterName: String
    var enableLPR: Bool?
    var lprPort: String?
    var enableLaserWriter: Bool?
    var enableImageWriterII: Bool?
    var enableImageWriterLQ: Bool?
    var enableDeskWriter: Bool?
    var enableStyleWriter: Bool?
    var imageWriterGreenBar: Bool?
    var autoStart: Bool?
}

@MainActor
final class PrintSharingService {
    private static let defaultsKey = "AfterTalkGUI.PrintSharingConfig.v1"

    @State var printerName: String = "AfterTalk"
    @State var selectedInterface: String = ""
    @State var enableLaserWriter: Bool = true
    @State var enableImageWriterII: Bool = false
    @State var enableImageWriterLQ: Bool = false
    @State var enableDeskWriter: Bool = false
    @State var enableStyleWriter: Bool = false
    @State var imageWriterGreenBar: Bool = PrintServerServiceConfiguration.Defaults.greenBarPaper
    @State var enableLPR: Bool = PrintServerServiceConfiguration.Defaults.enableLPR
    @State var lprPort: String = "\(PrintServerServiceConfiguration.Defaults.lprPort)"
    @State var autoStart: Bool = false
    @State var destinationKind: Int32 = PrintDestinationKind.savePDF.rawValue
    @State var outputDirectory: String = ""
    @State var cupsPrinterName: String = ""
    @State var availableCUPSPrinters: [String] = []

    /// Non-UI advanced options wired to `PrintServerServiceConfiguration` for MCP parity.
    var zone: String = PrintServerServiceConfiguration.Defaults.zone
    var maxConcurrentJobs: Int = PrintServerServiceConfiguration.Defaults.maxConcurrentJobs
    var lprBindHost: String = PrintServerServiceConfiguration.Defaults.lprBindHost
    var idleStatus: String? = nil
    var busyStatus: String? = nil

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "Virtual printers are off."
    @State var errorMessage: String = ""
    @State var boundInterface: String = ""
    @State var boundAddress: String = ""
    @State var boundLPRAddress: String = ""
    @State var boundLPRPort: UInt16 = 0
    @State var activePrinterSummary: String = ""

    @State var receivedJobs: [ReceivedPrintJobRecord] = []
    @State var selectedJobIndex: Int32 = -1

    var platformRuntime: AnyObject?
    var multiServer: PAPMultiPrinterServer?
    var serverTask: Task<Void, Never>?
    var peerNameResolver: (@Sendable (AppleTalkAddress) async -> String?)?

    init() {
        let defaultDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads")
            .appendingPathComponent("AfterTalk Prints")
            .path
        self.outputDirectory = defaultDir
        loadPersistedConfig()
        if self.outputDirectory.isEmpty {
            self.outputDirectory = defaultDir
        }
    }

    var enabledPrinterTypes: [ClassicPrinterType] {
        var types: [ClassicPrinterType] = []
        if enableLaserWriter { types.append(.laserWriter) }
        if enableImageWriterII { types.append(.imageWriterII) }
        if enableImageWriterLQ { types.append(.imageWriterLQ) }
        if enableDeskWriter { types.append(.deskWriter) }
        if enableStyleWriter { types.append(.styleWriter) }
        return types
    }

    var hasImageWriterEnabled: Bool {
        enableImageWriterII || enableImageWriterLQ
    }

    func persistConfig() {
        let cfg = PersistedPrintSharingConfig(
            printerName: printerName,
            selectedInterface: selectedInterface,
            destinationKind: destinationKind,
            outputDirectory: outputDirectory,
            cupsPrinterName: cupsPrinterName,
            enableLPR: enableLPR,
            lprPort: lprPort,
            enableLaserWriter: enableLaserWriter,
            enableImageWriterII: enableImageWriterII,
            enableImageWriterLQ: enableImageWriterLQ,
            enableDeskWriter: enableDeskWriter,
            enableStyleWriter: enableStyleWriter,
            imageWriterGreenBar: imageWriterGreenBar,
            autoStart: autoStart
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedPrintSharingConfig.self, from: data) else {
            return
        }
        printerName = cfg.printerName
        selectedInterface = cfg.selectedInterface
        // Clamp legacy destination indices gracefully
        if PrintDestinationKind(rawValue: cfg.destinationKind) != nil {
            destinationKind = cfg.destinationKind
        } else {
            destinationKind = PrintDestinationKind.savePDF.rawValue
        }
        outputDirectory = cfg.outputDirectory
        cupsPrinterName = cfg.cupsPrinterName
        enableLPR = cfg.enableLPR ?? false
        lprPort = cfg.lprPort ?? "\(LPRConstants.defaultPort)"
        enableLaserWriter = cfg.enableLaserWriter ?? true
        enableImageWriterII = cfg.enableImageWriterII ?? false
        enableImageWriterLQ = cfg.enableImageWriterLQ ?? false
        enableDeskWriter = cfg.enableDeskWriter ?? false
        enableStyleWriter = cfg.enableStyleWriter ?? false
        imageWriterGreenBar = cfg.imageWriterGreenBar ?? false
        autoStart = cfg.autoStart ?? false
    }

    func refreshCUPSPrinters() {
        Task { @MainActor [weak self] in
            let printers = await PrintOutputBackend.listCUPSPrintersAsync()
            guard let self else { return }
            self.availableCUPSPrinters = printers
            if self.cupsPrinterName.isEmpty || !printers.contains(self.cupsPrinterName) {
                self.cupsPrinterName = printers.first ?? ""
            }
        }
    }

    var currentOutputMode: PrintOutputMode? {
        let kind = PrintDestinationKind(rawValue: destinationKind) ?? .savePDF
        switch kind {
        case .savePDF:
            let path = outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return .savePDF(directory: URL(fileURLWithPath: path))
        case .savePNG:
            let path = outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return .savePNG(directory: URL(fileURLWithPath: path))
        case .savePostScript:
            let path = outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return .savePostScript(directory: URL(fileURLWithPath: path))
        case .cupsPrinter:
            let name = cupsPrinterName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            return .cupsPrinter(name: name)
        }
    }

    var parsedLPRPort: UInt16? {
        let trimmed = lprPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt16(trimmed), value > 0 else { return nil }
        return value
    }

    // Platform lifecycle lives in `DesktopServiceBackends+Native.swift` and `WASI/DesktopServiceBackends+WASI.swift`.

    func recordReceivedJob(_ record: ReceivedPrintJobRecord) {
        receivedJobs.insert(record, at: 0)
        if receivedJobs.count > 50 {
            receivedJobs.removeLast(receivedJobs.count - 50)
        }
        if selectedJobIndex < 0 {
            selectedJobIndex = 0
        }
    }

    /// Updates an existing print job entry in-place (for example when an asynchronous
    /// PostScript-to-PDF converter finishes or reports an error).
    func updateReceivedJob(
        id: UUID,
        format: String? = nil,
        detail: String? = nil,
        outputPath: String?? = nil,
        byteCount: Int? = nil
    ) {
        guard let idx = receivedJobs.firstIndex(where: { $0.id == id }) else { return }
        let existing = receivedJobs[idx]
        receivedJobs[idx] = ReceivedPrintJobRecord(
            id: existing.id,
            title: existing.title,
            fromAddress: existing.fromAddress,
            byteCount: byteCount ?? existing.byteCount,
            receivedAt: existing.receivedAt,
            format: format ?? existing.format,
            detail: detail ?? existing.detail,
            outputPath: outputPath ?? existing.outputPath,
            transport: existing.transport,
            printerType: existing.printerType,
            userHost: existing.userHost,
            queue: existing.queue
        )
    }


    var selectedJob: ReceivedPrintJobRecord? {
        let idx = Int(selectedJobIndex)
        guard idx >= 0, idx < receivedJobs.count else { return nil }
        return receivedJobs[idx]
    }

    func openSelectedJob() {
        guard let path = selectedJob?.outputPath else { return }
        PlatformBridge.openURL(URL(fileURLWithPath: path))
    }

    func revealSelectedJob() {
        guard let path = selectedJob?.outputPath else { return }
        PlatformBridge.revealInFileManager(URL(fileURLWithPath: path))
    }

    func openOutputFolder() {
        let path = outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        PlatformBridge.openURL(url)
    }

    func clearJobHistory() {
        receivedJobs.removeAll()
        selectedJobIndex = -1
    }
}

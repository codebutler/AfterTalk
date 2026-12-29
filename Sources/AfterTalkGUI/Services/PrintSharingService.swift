// PrintSharingService.swift
// AfterTalkGUI
//
// In-app Virtual Classic AppleTalk Printers (PAP: LaserWriter, ImageWriter II,
// ImageWriter LQ, HP DeskWriter, Color StyleWriter/GrayShare + optional RFC 1179 LPR)
// AND AirPrint / IPP 2.0-to-AppleTalk Printer Bridge service.

import Foundation
import AFPSession
import AirPrintBridge
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import Shared
import SwiftImGui

enum PrintJobTransport: String, Equatable {
    case pap = "PAP"
    case lpr = "LPR"
    case airPrint = "AirPrint"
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
    // AirPrint / IPP 2.0 Bridge persisted settings
    var enableAirPrintBridge: Bool?
    var airPrintBindHost: String?
    var airPrintPort: String?
    var airPrintEnableBonjour: Bool?
    var airPrintInterface: String?
    var airPrintZone: String?
    var airPrintPrinters: [AirPrintBridgedPrinterConfig]?
    var autoStartAirPrint: Bool?
}

@MainActor
final class PrintSharingService {
    private static let defaultsKey = "AfterTalkGUI.PrintSharingConfig.v1"
    var printRunToken: UInt64 = 0
    var airPrintRunToken: UInt64 = 0
    var pendingStopTask: Task<Void, Never>?
    var pendingAirPrintStopTask: Task<Void, Never>?

    /// Active sub-tab in Settings -> Printing (`0` = Virtual Printers, `1` = AirPrint Bridge).
    @State var selectedSettingsTab: Int32 = 0

    // MARK: - Virtual Classic AppleTalk Printers & LPR Config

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

    // MARK: - AirPrint / IPP 2.0 Bridge Config

    @State var enableAirPrintBridge: Bool = false
    @State var airPrintBindHost: String = AirPrintBridgeConfiguration.Defaults.bindHost
    @State var airPrintPort: String = "\(AirPrintBridgeConfiguration.Defaults.port)"
    @State var airPrintEnableBonjour: Bool = AirPrintBridgeConfiguration.Defaults.enableBonjour
    @State var airPrintInterface: String = ""
    @State var airPrintZone: String = AirPrintBridgeConfiguration.Defaults.zone
    @State var airPrintPrinters: [AirPrintBridgedPrinterConfig] = []
    @State var selectedAirPrintPrinterIndex: Int32 = -1
    @State var airPrintDraftName: String = ""
    @State var airPrintDraftTarget: String = ""
    @State var airPrintDraftTypeIndex: Int32 = 0
    @State var autoStartAirPrint: Bool = false

    // MARK: - Virtual Printers Runtime State

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "Virtual printers are off."
    @State var errorMessage: String = ""
    @State var boundInterface: String = ""
    @State var boundAddress: String = ""
    @State var boundLPRAddress: String = ""
    @State var boundLPRPort: UInt16 = 0
    @State var activePrinterSummary: String = ""

    // MARK: - AirPrint Bridge Runtime State

    @State var isAirPrintRunning: Bool = false
    @State var isAirPrintStarting: Bool = false
    @State var isScanningAirPrintPrinters: Bool = false
    @State var airPrintBoundAddress: String = ""
    @State var airPrintBoundPort: UInt16 = 0
    @State var airPrintStatusMessage: String = "AirPrint Bridge is off."
    @State var airPrintErrorMessage: String = ""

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

    var sharedAirPrintPrinters: [AirPrintBridgedPrinterConfig] {
        airPrintPrinters.filter(\.enabled)
    }

    var parsedAirPrintPort: UInt16? {
        let trimmed = airPrintPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt16(trimmed), value > 0 else { return nil }
        return value
    }

    var isAnyRunning: Bool {
        isRunning || isAirPrintRunning
    }

    var isAnyStarting: Bool {
        isStarting || isAirPrintStarting
    }

    var hasAnyError: Bool {
        !errorMessage.isEmpty || !airPrintErrorMessage.isEmpty
    }

    func canStartVirtualPrinters(availableInterfaces: [String]) -> Bool {
        let hasAnyPrinter = !enabledPrinterTypes.isEmpty || enableLPR
        return hasAnyPrinter && (!availableInterfaces.isEmpty || enableLPR) && currentOutputMode != nil
    }

    func canStartAirPrintBridge(availableInterfaces: [String]) -> Bool {
        guard PlatformBridge.supportsAirPrintBridge else { return false }
        return enableAirPrintBridge
            && !sharedAirPrintPrinters.isEmpty
            && parsedAirPrintPort != nil
            && !availableInterfaces.isEmpty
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
            autoStart: autoStart,
            enableAirPrintBridge: enableAirPrintBridge,
            airPrintBindHost: airPrintBindHost,
            airPrintPort: airPrintPort,
            airPrintEnableBonjour: airPrintEnableBonjour,
            airPrintInterface: airPrintInterface,
            airPrintZone: airPrintZone,
            airPrintPrinters: airPrintPrinters,
            autoStartAirPrint: autoStartAirPrint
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

        enableAirPrintBridge = cfg.enableAirPrintBridge ?? false
        airPrintBindHost = cfg.airPrintBindHost ?? AirPrintBridgeConfiguration.Defaults.bindHost
        airPrintPort = cfg.airPrintPort ?? "\(AirPrintBridgeConfiguration.Defaults.port)"
        airPrintEnableBonjour = cfg.airPrintEnableBonjour ?? AirPrintBridgeConfiguration.Defaults.enableBonjour
        airPrintInterface = cfg.airPrintInterface ?? ""
        airPrintZone = cfg.airPrintZone ?? AirPrintBridgeConfiguration.Defaults.zone
        airPrintPrinters = AirPrintBridgeConfiguration.deduplicateSlugs(cfg.airPrintPrinters ?? [])
        autoStartAirPrint = cfg.autoStartAirPrint ?? false
        if !airPrintPrinters.isEmpty {
            selectedAirPrintPrinterIndex = 0
        }
    }

    /// Merge live NBP-discovered AppleTalk printers into `airPrintPrinters`, updating their
    /// cached network addresses while preserving user-chosen "Share via AirPrint" toggles.
    func mergeDiscoveredPrinters(_ discovered: [DiscoveredServer]) {
        var updated = airPrintPrinters
        var changed = false

        for item in discovered {
            guard let kind = ClassicPrinterType.from(nbpType: item.type) else { continue }
            let target = "\(item.object):\(item.type)"
            let addr = "\(item.network).\(item.node).\(item.socket)"
            if let existingIdx = updated.firstIndex(where: {
                $0.appleTalkTarget.caseInsensitiveCompare(target) == .orderedSame
                    || ($0.displayName.caseInsensitiveCompare(item.object) == .orderedSame && $0.printerType == kind)
            }) {
                if updated[existingIdx].address != addr || updated[existingIdx].zone != item.zone {
                    updated[existingIdx].address = addr
                    updated[existingIdx].zone = item.zone
                    changed = true
                }
            } else {
                updated.append(AirPrintBridgedPrinterConfig(
                    displayName: item.object,
                    appleTalkTarget: target,
                    printerType: kind,
                    zone: item.zone,
                    address: addr,
                    enabled: false
                ))
                changed = true
            }
        }

        if changed {
            airPrintPrinters = AirPrintBridgeConfiguration.deduplicateSlugs(updated)
            if selectedAirPrintPrinterIndex < 0 && !airPrintPrinters.isEmpty {
                selectedAirPrintPrinterIndex = 0
            }
            persistConfig()
        }
    }

    func toggleAirPrintPrinter(at index: Int, enabled: Bool) {
        guard index >= 0 && index < airPrintPrinters.count else { return }
        airPrintPrinters[index].enabled = enabled
        persistConfig()
    }

    func toggleAirPrintPrinterColor(at index: Int, color: Bool) {
        guard index >= 0 && index < airPrintPrinters.count else { return }
        airPrintPrinters[index].colorSupported = color
        persistConfig()
    }

    func addManualAirPrintPrinter() {
        let target = airPrintDraftTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        let name = airPrintDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let types = ClassicPrinterType.allCases
        let idx = max(0, min(types.count - 1, Int(airPrintDraftTypeIndex)))
        let pType = types[idx]
        let isAddr = (try? AppleTalkAddressParser.parse(target)) != nil
        let entry = AirPrintBridgedPrinterConfig(
            displayName: name.isEmpty ? target : name,
            appleTalkTarget: target,
            printerType: pType,
            zone: airPrintZone,
            address: isAddr ? target : "",
            enabled: true
        )
        airPrintPrinters = AirPrintBridgeConfiguration.deduplicateSlugs(airPrintPrinters + [entry])
        selectedAirPrintPrinterIndex = Int32(airPrintPrinters.count - 1)
        airPrintDraftName = ""
        airPrintDraftTarget = ""
        persistConfig()
    }

    func removeSelectedAirPrintPrinter() {
        let idx = Int(selectedAirPrintPrinterIndex)
        guard idx >= 0 && idx < airPrintPrinters.count else { return }
        airPrintPrinters.remove(at: idx)
        if airPrintPrinters.isEmpty {
            selectedAirPrintPrinterIndex = -1
        } else {
            selectedAirPrintPrinterIndex = Int32(min(idx, airPrintPrinters.count - 1))
        }
        persistConfig()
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

    // Platform lifecycle lives in `DesktopServiceBackends+Native.swift` and `WASI/Backends/PrintSharing+WASI.swift`.

    func recordReceivedJob(_ record: ReceivedPrintJobRecord) {
        receivedJobs.insert(record, at: 0)
        if receivedJobs.count > 50 {
            receivedJobs.removeLast(receivedJobs.count - 50)
        }
        if selectedJobIndex < 0 {
            selectedJobIndex = 0
        }
    }

    /// Inserts or updates an AirPrint bridge job row in-place as it progresses from
    /// `Printing` to `Forwarded` / `Canceled` / `Error`.
    func recordOrUpdateAirPrintJob(_ event: AirPrintJobEvent) {
        let formatLabel: String
        switch event.state {
        case .processing: formatLabel = "Printing..."
        case .completed: formatLabel = "Forwarded"
        case .canceled: formatLabel = "Canceled"
        case .aborted: formatLabel = "Error"
        default: formatLabel = "Queued"
        }
        let byteCount = event.forwardedBytes > 0 ? event.forwardedBytes : event.incomingBytes
        if receivedJobs.contains(where: { $0.id == event.recordID }) {
            updateReceivedJob(
                id: event.recordID,
                format: formatLabel,
                detail: event.detail,
                outputPath: .some(nil),
                byteCount: byteCount
            )
        } else {
            recordReceivedJob(ReceivedPrintJobRecord(
                id: event.recordID,
                title: event.jobName,
                fromAddress: event.remoteAddress,
                byteCount: byteCount,
                receivedAt: event.timestamp,
                format: formatLabel,
                detail: event.detail,
                outputPath: nil,
                transport: .airPrint,
                printerType: event.printerType,
                userHost: event.requestingUser,
                queue: event.printerName
            ))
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

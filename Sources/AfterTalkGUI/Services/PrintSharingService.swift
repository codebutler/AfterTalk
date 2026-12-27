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

    private var multiServer: PAPMultiPrinterServer?
    #if !os(WASI)
    private var lprServer: LPRServer?
    #endif
    private var serverTask: Task<Void, Never>?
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

    func start(availableInterfaces: [String], useXPC: Bool = false, allowEphemeralPort: Bool = false) {
        #if os(WASI)
        errorMessage = "Virtual Print Server requires the native desktop app."
        #else
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard let outputMode = currentOutputMode else {
            let kind = PrintDestinationKind(rawValue: destinationKind) ?? .savePDF
            if kind == .cupsPrinter {
                errorMessage = "Select a local CUPS printer before starting virtual printers."
            } else {
                errorMessage = "Choose an output folder before starting virtual printers."
            }
            return
        }

        let selectedTypes = enabledPrinterTypes
        let lprEnabled = enableLPR
        guard !selectedTypes.isEmpty || lprEnabled else {
            errorMessage = "Enable at least one virtual AppleTalk printer type or LPR."
            return
        }

        let effectiveLPRPort: UInt16
        if lprEnabled {
            if let port = parsedLPRPort {
                effectiveLPRPort = port
            } else if allowEphemeralPort && lprPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                effectiveLPRPort = 0
            } else {
                errorMessage = "Enter a valid LPR TCP port (1–65535)."
                return
            }
        } else {
            effectiveLPRPort = LPRConstants.defaultPort
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        let useAppleTalk: Bool
        if !selectedTypes.isEmpty && !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            useAppleTalk = true
        } else if !selectedTypes.isEmpty, let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
            useAppleTalk = true
        } else if lprEnabled {
            interfaceName = ""
            useAppleTalk = false
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let cleanName = printerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBaseName = cleanName.isEmpty ? "AfterTalk" : cleanName
        let serviceConfig = PrintServerServiceConfiguration(
            printerName: effectiveBaseName,
            printerTypes: selectedTypes,
            zone: zone,
            maxConcurrentJobs: maxConcurrentJobs,
            greenBarPaper: imageWriterGreenBar,
            enableLPR: lprEnabled,
            lprOnly: !useAppleTalk && lprEnabled,
            lprBindHost: lprBindHost,
            lprPort: effectiveLPRPort,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
        let processingOptions = serviceConfig.processingOptions
        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()

        let papConfigs = serviceConfig.buildPAPConfigurations()
        let lprConfig = serviceConfig.buildLPRConfiguration()

        let ifaceLabel = useAppleTalk ? NetworkInterfaceDisplay.shortLabel(for: interfaceName) : "LPR (TCP/IP)"
        isStarting = true
        statusMessage = "Starting virtual printer(s) on \(ifaceLabel)..."

        // Prepare shared IO or XPC per-socket factory
        enum PAPTransportSetup {
            case none
            case sharedIO(any AppleTalkDatagramIO)
            case xpcFactory
        }

        let papSetup: PAPTransportSetup
        if useAppleTalk && !papConfigs.isEmpty {
            do {
                let transport = try AppleTalkDatagramOpener.resolveTransport(interface: interfaceName)
                #if os(macOS)
                if case .etherTalk = transport, useXPC {
                    papSetup = .xpcFactory
                } else {
                    papSetup = .sharedIO(try AppleTalkDatagramOpener.make(
                        transport: transport,
                        mode: .standalone,
                        isServerNode: true
                    ).io)
                }
                #else
                _ = useXPC
                papSetup = .sharedIO(try AppleTalkDatagramOpener.make(
                    transport: transport,
                    mode: .standalone,
                    isServerNode: true
                ).io)
                #endif
            } catch {
                isStarting = false
                errorMessage = error.localizedDescription
                return
            }
        } else {
            papSetup = .none
        }

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolver = self.peerNameResolver

            var activePAP: PAPMultiPrinterServer?
            var activeLPR: LPRServer?

            do {
                if lprEnabled {
                    let lpr = LPRServer(
                        configuration: lprConfig,
                        onJobReceived: { [weak self] job in
                            let record: ReceivedPrintJobRecord
                            do {
                                let result = try await PrintOutputBackend.processAsync(job: job, mode: outputMode)
                                record = ReceivedPrintJobRecord(
                                    id: job.id,
                                    title: job.title,
                                    fromAddress: job.peerAddress,
                                    byteCount: job.data.count,
                                    receivedAt: job.receivedAt,
                                    format: result.format,
                                    detail: result.detail,
                                    outputPath: result.outputURL?.path,
                                    transport: .lpr,
                                    printerType: .laserWriter,
                                    userHost: job.userHostDisplay,
                                    queue: job.effectiveQueue
                                )
                            } catch {
                                record = ReceivedPrintJobRecord(
                                    id: job.id,
                                    title: job.title,
                                    fromAddress: job.peerAddress,
                                    byteCount: job.data.count,
                                    receivedAt: job.receivedAt,
                                    format: "Error",
                                    detail: "\(error)",
                                    outputPath: nil,
                                    transport: .lpr,
                                    printerType: .laserWriter,
                                    userHost: job.userHostDisplay,
                                    queue: job.effectiveQueue
                                )
                            }
                            await MainActor.run { [weak self] in
                                self?.recordReceivedJob(record)
                            }
                        }
                    )
                    let boundPort = try await lpr.start()
                    activeLPR = lpr
                    self.lprServer = lpr
                    self.boundLPRPort = boundPort
                    let hostIP = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
                    self.boundLPRAddress = "\(hostIP):\(boundPort)"
                }

                let jobCallback: @Sendable (PAPReceivedJob) async -> Void = { [weak self] job in
                    let title = job.metadata.title ?? "\(job.printerType.displayName) Job"
                    let peerName = await resolver?(job.sourceAddress)
                    let from = peerName ?? "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                    let record: ReceivedPrintJobRecord
                    do {
                        let result = try await PrintOutputBackend.processAsync(
                            job: job,
                            mode: outputMode,
                            options: processingOptions
                        )
                        record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: from,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: result.format,
                            detail: result.detail,
                            outputPath: result.outputURL?.path,
                            transport: .pap,
                            printerType: job.printerType
                        )
                    } catch {
                        record = ReceivedPrintJobRecord(
                            id: job.id,
                            title: title,
                            fromAddress: from,
                            byteCount: job.data.count,
                            receivedAt: job.receivedAt,
                            format: "Error",
                            detail: "\(error)",
                            outputPath: nil,
                            transport: .pap,
                            printerType: job.printerType
                        )
                    }
                    await MainActor.run { [weak self] in
                        self?.recordReceivedJob(record)
                    }
                }

                let multi: PAPMultiPrinterServer?
                switch papSetup {
                case .none:
                    multi = nil
                case .sharedIO(let io):
                    multi = PAPMultiPrinterServer(
                        io: io,
                        interface: interfaceName,
                        ownsIO: true,
                        configurations: papConfigs,
                        onJobReceived: jobCallback
                    )
                case .xpcFactory:
                    #if os(macOS)
                    multi = PAPMultiPrinterServer(
                        interface: interfaceName,
                        configurations: papConfigs,
                        makeIO: { socket in XPCDDPDatagramIO(socket: socket) },
                        onJobReceived: jobCallback
                    )
                    #else
                    multi = nil
                    #endif
                }

                if let multi {
                    self.multiServer = multi
                    let boundList = try await multi.start()
                    activePAP = multi
                    self.boundInterface = interfaceName
                    if let first = boundList.first {
                        self.boundAddress = "\(first.address.network).\(first.address.node)"
                    }
                    self.activePrinterSummary = boundList.map(\.printerType.displayName).joined(separator: ", ")
                }

                self.isStarting = false
                self.isRunning = true
                if !self.activePrinterSummary.isEmpty && !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(ifaceLabel) & LPR (\(self.boundLPRAddress))"
                } else if !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing LPR on \(self.boundLPRAddress)"
                } else {
                    self.statusMessage = "Sharing \(self.activePrinterSummary) on \(ifaceLabel) (\(self.boundAddress))"
                }

                while !Task.isCancelled && self.isRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch let lprError as LPRServerError {
                self.errorMessage = lprError.localizedDescription
            } catch {
                self.errorMessage = PlatinumForm.friendlyError(error)
            }

            await activeLPR?.stop()
            await activePAP?.stop()
            self.lprServer = nil
            self.multiServer = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            self.boundLPRAddress = ""
            self.boundLPRPort = 0
            self.activePrinterSummary = ""
            if self.errorMessage.isEmpty {
                self.statusMessage = "Virtual printers are off."
            } else {
                self.statusMessage = "Virtual printers stopped."
            }
        }
        #endif
    }

    private func recordReceivedJob(_ record: ReceivedPrintJobRecord) {
        receivedJobs.insert(record, at: 0)
        if receivedJobs.count > 50 {
            receivedJobs.removeLast(receivedJobs.count - 50)
        }
        if selectedJobIndex < 0 {
            selectedJobIndex = 0
        }
    }

    func stop(persistStop: Bool = true) {
        #if os(WASI)
        isRunning = false
        isStarting = false
        statusMessage = "Virtual printers are off."
        #else
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || multiServer != nil || lprServer != nil else {
            statusMessage = "Virtual printers are off."
            return
        }
        statusMessage = "Stopping virtual printers..."
        isRunning = false
        isStarting = false
        serverTask?.cancel()
        serverTask = nil
        let activePAP = multiServer
        let activeLPR = lprServer
        multiServer = nil
        lprServer = nil
        boundInterface = ""
        boundAddress = ""
        boundLPRAddress = ""
        boundLPRPort = 0
        activePrinterSummary = ""
        if activePAP != nil || activeLPR != nil {
            Task {
                await activeLPR?.stop()
                await activePAP?.stop()
            }
        }
        #endif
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

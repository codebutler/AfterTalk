// PrintSharingService.swift
// AfterTalkGUI
//
// In-app Virtual LaserWriter (PAP + optional RFC 1179 LPR spooler) service.
// Advertises "<printerName>:LaserWriter@*" over AppleTalk, optionally listens on
// TCP port 515 (configurable) for RFC 1179 LPR jobs from Mac OS 8.1-9 Desktop Printer
// Utility, answers PostScript DSC 2.0 queries, and routes received jobs to PDF files,
// raw .ps files, or a local CUPS printer.

import Foundation
import AppleTalkCore
import AFPProtocol
import PAPProtocol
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
        self.userHost = userHost
        self.queue = queue
    }
}

enum PrintDestinationKind: Int32, CaseIterable {
    case savePDF = 0
    case savePostScript = 1
    case cupsPrinter = 2

    var label: String {
        switch self {
        case .savePDF: return "Save as PDF"
        case .savePostScript: return "Save as PostScript"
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
}

@MainActor
final class PrintSharingService {
    private static let defaultsKey = "AfterTalkGUI.PrintSharingConfig.v1"

    @State var printerName: String = "AfterTalk LaserWriter"
    @State var selectedInterface: String = ""
    @State var enableLPR: Bool = false
    @State var lprPort: String = "\(LPRConstants.defaultPort)"
    @State var destinationKind: Int32 = PrintDestinationKind.savePDF.rawValue
    @State var outputDirectory: String = ""
    @State var cupsPrinterName: String = ""
    @State var availableCUPSPrinters: [String] = []

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "Virtual LaserWriter is off."
    @State var errorMessage: String = ""
    @State var boundInterface: String = ""
    @State var boundAddress: String = ""
    @State var boundLPRAddress: String = ""

    @State var receivedJobs: [ReceivedPrintJobRecord] = []
    @State var selectedJobIndex: Int32 = -1

    private var server: PAPServer?
    private var lprServer: LPRServer?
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

    func persistConfig() {
        let cfg = PersistedPrintSharingConfig(
            printerName: printerName,
            selectedInterface: selectedInterface,
            destinationKind: destinationKind,
            outputDirectory: outputDirectory,
            cupsPrinterName: cupsPrinterName,
            enableLPR: enableLPR,
            lprPort: lprPort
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
        destinationKind = cfg.destinationKind
        outputDirectory = cfg.outputDirectory
        cupsPrinterName = cfg.cupsPrinterName
        enableLPR = cfg.enableLPR ?? false
        lprPort = cfg.lprPort ?? "\(LPRConstants.defaultPort)"
    }

    func refreshCUPSPrinters() {
        Task.detached(priority: .utility) {
            let printers = PrintOutputBackend.listCUPSPrinters()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.availableCUPSPrinters = printers
                if self.cupsPrinterName.isEmpty || !printers.contains(self.cupsPrinterName) {
                    self.cupsPrinterName = printers.first ?? ""
                }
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

    func start(availableInterfaces: [String], useXPC: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard let outputMode = currentOutputMode else {
            let kind = PrintDestinationKind(rawValue: destinationKind) ?? .savePDF
            if kind == .cupsPrinter {
                errorMessage = "Select a local CUPS printer before starting Virtual LaserWriter."
            } else {
                errorMessage = "Choose an output folder before starting Virtual LaserWriter."
            }
            return
        }

        let lprEnabled = enableLPR
        let effectiveLPRPort: UInt16
        if lprEnabled {
            guard let port = parsedLPRPort else {
                errorMessage = "Enter a valid LPR TCP port (1–65535)."
                return
            }
            effectiveLPRPort = port
        } else {
            effectiveLPRPort = LPRConstants.defaultPort
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        let useAppleTalk: Bool
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
            useAppleTalk = true
        } else if let first = validInterfaces.first {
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
        let effectiveName = cleanName.isEmpty ? "AfterTalk LaserWriter" : cleanName
        persistConfig()

        let papConfig = PAPServerConfiguration(printerName: effectiveName)
        let ifaceLabel = useAppleTalk ? NetworkInterfaceDisplay.shortLabel(for: interfaceName) : "LPR (TCP/IP)"
        isStarting = true
        statusMessage = "Starting \"\(effectiveName)\" on \(ifaceLabel)..."

        let papIO: AppleTalkDatagramIO?
        if useAppleTalk {
            let lowerIface = interfaceName.lowercased()
            if TashTalkConstants.isTashTalkInterface(interfaceName) {
                guard let devPath = TashTalkConstants.parseSpec(interfaceName) else {
                    isStarting = false
                    errorMessage = "Invalid TashTalk serial device: \(interfaceName)"
                    return
                }
                papIO = TashTalkService(devicePath: devPath, isServerNode: true)
            } else if lowerIface.hasPrefix(LToUDPConstants.interfacePrefix) {
                let spec = LToUDPConstants.parseSpec(interfaceName)
                papIO = LToUDPService(
                    group: spec?.group ?? LToUDPConstants.defaultMulticastGroup,
                    port: spec?.port ?? LToUDPConstants.defaultPort,
                    isServerNode: true
                )
            } else if lowerIface.hasPrefix(AURPConstants.interfacePrefix) {
                guard let spec = AURPConstants.parseSpec(interfaceName) else {
                    isStarting = false
                    errorMessage = "Invalid AURP peer address: \(interfaceName)"
                    return
                }
                papIO = AURPTunnelService(
                    peerHost: spec.peerHost,
                    peerPort: spec.peerPort,
                    localPort: spec.localPort
                )
            } else {
                #if os(macOS)
                papIO = useXPC
                    ? XPCDDPDatagramIO(socket: papConfig.slsSocket)
                    : LocalAppleTalkService()
                #else
                papIO = LocalAppleTalkService()
                #endif
            }
        } else {
            papIO = nil
        }

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolver = self.peerNameResolver

            var activePAP: PAPServer?
            var activeLPR: LPRServer?

            do {
                if lprEnabled {
                    let lprConfig = LPRServerConfiguration(
                        printerName: effectiveName,
                        port: effectiveLPRPort
                    )
                    let lpr = LPRServer(
                        configuration: lprConfig,
                        onJobReceived: { [weak self] job in
                            let record: ReceivedPrintJobRecord
                            do {
                                let result = try PrintOutputBackend.process(job: job, mode: outputMode)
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
                    let hostIP = LPRNetworkHelper.localIPv4Addresses().first ?? "127.0.0.1"
                    self.boundLPRAddress = "\(hostIP):\(boundPort)"
                }

                if let io = papIO {
                    let pap = PAPServer(
                        io: io,
                        interface: interfaceName,
                        ownsIO: true,
                        configuration: papConfig,
                        onJobReceived: { [weak self] job in
                            let title = job.metadata.title ?? "Untitled"
                            let peerName = await resolver?(job.sourceAddress)
                            let from = peerName ?? "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                            let record: ReceivedPrintJobRecord
                            do {
                                let result = try PrintOutputBackend.process(job: job, mode: outputMode)
                                record = ReceivedPrintJobRecord(
                                    id: job.id,
                                    title: title,
                                    fromAddress: from,
                                    byteCount: job.data.count,
                                    receivedAt: job.receivedAt,
                                    format: result.format,
                                    detail: result.detail,
                                    outputPath: result.outputURL?.path,
                                    transport: .pap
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
                                    transport: .pap
                                )
                            }
                            await MainActor.run { [weak self] in
                                self?.recordReceivedJob(record)
                            }
                        }
                    )
                    self.server = pap
                    let sls = try await pap.start()
                    activePAP = pap
                    self.boundInterface = interfaceName
                    self.boundAddress = "\(sls.network).\(sls.node).\(sls.socket)"
                }

                self.isStarting = false
                self.isRunning = true
                if !self.boundAddress.isEmpty && !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing \"\(effectiveName)\" on \(ifaceLabel) (\(self.boundAddress)) & LPR (\(self.boundLPRAddress))"
                } else if !self.boundLPRAddress.isEmpty {
                    self.statusMessage = "Sharing \"\(effectiveName)\" on LPR (\(self.boundLPRAddress))"
                } else {
                    self.statusMessage = "Sharing \"\(effectiveName)\" on \(ifaceLabel) (\(self.boundAddress))"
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
            self.server = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            self.boundLPRAddress = ""
            if self.errorMessage.isEmpty {
                self.statusMessage = "Virtual LaserWriter is off."
            } else {
                self.statusMessage = "Virtual LaserWriter stopped."
            }
        }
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

    func stop() {
        guard isRunning || isStarting || server != nil || lprServer != nil else {
            statusMessage = "Virtual LaserWriter is off."
            return
        }
        statusMessage = "Stopping Virtual LaserWriter..."
        isRunning = false
        isStarting = false
        serverTask?.cancel()
        serverTask = nil
        let activePAP = server
        let activeLPR = lprServer
        server = nil
        lprServer = nil
        boundInterface = ""
        boundAddress = ""
        boundLPRAddress = ""
        if activePAP != nil || activeLPR != nil {
            Task {
                await activeLPR?.stop()
                await activePAP?.stop()
            }
        }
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

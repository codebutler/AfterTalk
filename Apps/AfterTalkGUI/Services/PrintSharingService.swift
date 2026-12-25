// PrintSharingService.swift
// AfterTalkGUI
//
// In-app Virtual LaserWriter (PAP / PostScript spooler) service.
// Advertises "<printerName>:LaserWriter@*" over AppleTalk, answers DSC 2.0 queries,
// and routes received PostScript jobs to PDF files, raw .ps files, or a local CUPS printer.

import Foundation
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import SwiftImGui

struct ReceivedPrintJobRecord: Identifiable, Equatable {
    let id: UUID
    let title: String
    let fromAddress: String
    let byteCount: Int
    let receivedAt: Date
    let format: String
    let detail: String
    let outputPath: String?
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
}

@MainActor
final class PrintSharingService {
    private static let defaultsKey = "AfterTalkGUI.PrintSharingConfig.v1"

    @State var printerName: String = "AfterTalk LaserWriter"
    @State var selectedInterface: String = ""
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

    @State var receivedJobs: [ReceivedPrintJobRecord] = []
    @State var selectedJobIndex: Int32 = -1

    private var server: PAPServer?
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
            cupsPrinterName: cupsPrinterName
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

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let interfaceName: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            interfaceName = selectedInterface
        } else if let first = validInterfaces.first {
            interfaceName = first
            selectedInterface = first
        } else {
            errorMessage = "No active network interface is available."
            return
        }

        let cleanName = printerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = cleanName.isEmpty ? "AfterTalk LaserWriter" : cleanName
        persistConfig()

        let config = PAPServerConfiguration(printerName: effectiveName)
        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: interfaceName)
        isStarting = true
        statusMessage = "Starting \"\(effectiveName)\" on \(ifaceLabel)..."

        let io: AppleTalkDatagramIO
        let lowerIface = interfaceName.lowercased()
        if lowerIface.hasPrefix(LToUDPConstants.interfacePrefix) {
            let spec = LToUDPConstants.parseSpec(interfaceName)
            io = LToUDPService(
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
            io = AURPTunnelService(
                peerHost: spec.peerHost,
                peerPort: spec.peerPort,
                localPort: spec.localPort
            )
        } else {
            #if os(macOS)
            io = useXPC
                ? XPCDDPDatagramIO(socket: config.slsSocket)
                : LocalAppleTalkService()
            #else
            io = LocalAppleTalkService()
            #endif
        }

        serverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let papServer = PAPServer(
                io: io,
                interface: interfaceName,
                ownsIO: true,
                configuration: config,
                onJobReceived: { [weak self] job in
                    let title = job.metadata.title ?? "Untitled"
                    let resolver = await MainActor.run { self?.peerNameResolver }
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
                            outputPath: result.outputURL?.path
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
                            outputPath: nil
                        )
                    }
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.receivedJobs.insert(record, at: 0)
                        if self.receivedJobs.count > 50 {
                            self.receivedJobs.removeLast(self.receivedJobs.count - 50)
                        }
                        if self.selectedJobIndex < 0 {
                            self.selectedJobIndex = 0
                        }
                    }
                }
            )

            self.server = papServer
            do {
                let sls = try await papServer.start()
                self.isStarting = false
                self.isRunning = true
                self.boundInterface = interfaceName
                self.boundAddress = "\(sls.network).\(sls.node).\(sls.socket)"
                self.statusMessage = "Sharing \"\(effectiveName)\" on \(ifaceLabel) (\(self.boundAddress))"

                while !Task.isCancelled && self.isRunning {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            } catch is CancellationError {
                // Normal stop
            } catch {
                self.errorMessage = PlatinumForm.friendlyError(error)
            }

            await papServer.stop()
            self.server = nil
            self.isStarting = false
            self.isRunning = false
            self.boundInterface = ""
            self.boundAddress = ""
            if self.errorMessage.isEmpty {
                self.statusMessage = "Virtual LaserWriter is off."
            } else {
                self.statusMessage = "Virtual LaserWriter stopped."
            }
        }
    }

    func stop() {
        guard isRunning || isStarting || server != nil else {
            statusMessage = "Virtual LaserWriter is off."
            return
        }
        statusMessage = "Stopping Virtual LaserWriter..."
        isRunning = false
        isStarting = false
        serverTask?.cancel()
        serverTask = nil
        if let active = server {
            server = nil
            Task { await active.stop() }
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

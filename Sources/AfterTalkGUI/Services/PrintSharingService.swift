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

/// How a print job has arrived.
enum PrintJobTransport: String, Equatable {
    case pap = "PAP"
    case lpr = "LPR"
    case airPrint = "AirPrint"
}

/// A print job that a virtual printer has received.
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

/// What is done with the print jobs that arrive.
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

/// What the user types to add an AppleTalk printer to the list, or to change one.
struct AirPrintPrinterDraft {
    /// The printer in `airPrintPrinters` that is changed, `nil` for a new one.
    var index: Int?
    var name = ""
    var target = ""
    var type: ClassicPrinterType = .laserWriter
    var color = AirPrintBridgedPrinterConfig.defaultColorSupport(for: .laserWriter)

    var isComplete: Bool { target.contains { !$0.isWhitespace } }
}

/// Runs the virtual printers and the AirPrint bridge, and keeps their settings.
@MainActor
final class PrintSharingService: Sendable {
    let activityWindow = ActivityWindow(name: "printers", title: "Printing Activity", otherNames: ["printing_activity"])

    static let settings = StoredSettings<PrintSharingService>(
        key: "AfterTalkGUI.PrintSharingConfig.v1",
        fields: [
            .value("destinationKind", get: { $0.destinationKind }, set: {
                $0.destinationKind = (PrintDestinationKind(rawValue: $1) ?? .savePDF).rawValue
            }),
            .value("outputDirectory", \.outputDirectory),
            .value("cupsPrinterName", \.cupsPrinterName),
            .value("enableLPR", \.enableLPR),
            .value("lprPort", \.lprPort),
            .value("virtualPrinters", get: { $0.enabledPrinterTypes.map(\.rawValue) }, set: {
                $0.enabledPrinters = Set($1.compactMap(ClassicPrinterType.init(rawValue:)))
            }),
            .value("imageWriterGreenBar", \.imageWriterGreenBar),
            .value("autoStart", \.autoStart),
            .value("airPrintBindHost", \.airPrintBindHost),
            .value("airPrintPort", \.airPrintPort),
            .value("airPrintEnableBonjour", \.airPrintEnableBonjour),
            .value("airPrintZone", \.airPrintZone),
            .value("airPrintPrinters", get: { $0.airPrintPrinters }, set: {
                $0.airPrintPrinters = AirPrintBridgeConfiguration.deduplicateSlugs($1)
            }),
            .value("autoStartAirPrint", \.autoStartAirPrint),
        ]
    )

    private let runner = ServiceRunner()
    let airPrintRunner = ServiceRunner()

    /// Tab in Settings > Printing: `0` = Printers, `1` = Settings.
    @State var selectedSettingsTab: Int32 = 0

    // MARK: - Virtual Classic AppleTalk Printers & LPR Config

    /// The name to start with, from Settings > Network.
    var computerName: () -> String = { ComputerName.system }
    /// The name that the printers were last started with. Each printer adds its type to it.
    @State var printerName: String = ""
    /// The printers that are on. Any of ``ClassicPrinterType/hostable``.
    @State var enabledPrinters: Set<ClassicPrinterType> = [.laserWriter]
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

    @State var airPrintBindHost: String = AirPrintBridgeConfiguration.Defaults.bindHost
    @State var airPrintPort: String = "\(AirPrintBridgeConfiguration.Defaults.port)"
    @State var airPrintEnableBonjour: Bool = AirPrintBridgeConfiguration.Defaults.enableBonjour
    /// Where the running bridge looks for its printers.
    var airPrintNetworks: [AppleTalkServedNetwork] = []
    @State var airPrintZone: String = AirPrintBridgeConfiguration.Defaults.zone
    @State var airPrintPrinters: [AirPrintBridgedPrinterConfig] = []
    /// The selected row in the list of printers, which has the virtual ones first. `-1` if none is.
    @State var selectedPrinterRow: Int32 = -1
    /// The selected one of `airPrintPrinters`, `-1` if none of them is.
    var selectedAirPrintPrinterIndex: Int32 {
        get { max(-1, selectedPrinterRow - Int32(ClassicPrinterType.hostable.count)) }
        set { selectedPrinterRow = newValue < 0 ? -1 : newValue + Int32(ClassicPrinterType.hostable.count) }
    }
    @State var showAirPrintModal: Bool = false
    @State var airPrintDraft = AirPrintPrinterDraft()
    @State var autoStartAirPrint: Bool = false

    // MARK: - Virtual Printers Runtime State

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "Virtual Printers are off."
    @State var errorMessage: String = ""
    /// The AppleTalk networks that the virtual printers are on.
    @State var networks: [AppleTalkServedNetwork] = []
    /// Why there are no virtual printers on some of them, or "".
    var networkWarning: String { NetworkInterfaceDisplay.problems(of: networks) }
    /// Every virtual printer on every network.
    var networkPrinters: [PAPBoundPrinter] = []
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

    /// The LPR server of this platform, while it runs.
    var platformRuntime: AnyObject?
    /// The AirPrint bridge, while it runs.
    var airPrintRuntime: AnyObject?
    /// Waits for accepted AirPrint jobs, to start the bridge again with other printers.
    private var airPrintChange: Task<Void, Never>?
    /// The virtual AppleTalk printers, while they run.
    private(set) var livePrinters: (@Sendable () async -> PrinterServers.Snapshot)?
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

    /// The printers that are on, in the order of the list.
    var enabledPrinterTypes: [ClassicPrinterType] {
        ClassicPrinterType.hostable.filter(enabledPrinters.contains)
    }

    /// The name that a virtual printer has in the Chooser, or will have once it runs.
    func chooserName(of printer: ClassicPrinterType) -> String {
        printer.derivedPrinterName(fromBaseName: isRunning && !printerName.isEmpty ? printerName : computerName())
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

    /// The title of Settings > Printing and of Printing Activity.
    var statusTitle: String {
        isAnyRunning ? "Printing is on." : isAnyStarting ? "Starting Printing..." : "Printing is off."
    }

    var hasAnyError: Bool {
        !errorMessage.isEmpty || !airPrintErrorMessage.isEmpty
    }

    var canStartVirtualPrinters: Bool {
        (!enabledPrinterTypes.isEmpty || enableLPR) && currentOutputMode != nil
    }

    var canStartAirPrintBridge: Bool {
        guard PlatformBridge.supportsAirPrintBridge else { return false }
        return !sharedAirPrintPrinters.isEmpty
            && parsedAirPrintPort != nil
    }

    func persistConfig() {
        Self.settings.save(self)
    }

    private func loadPersistedConfig() {
        _ = Self.settings.load(into: self)
    }

    /// Merge live NBP-discovered AppleTalk printers into `airPrintPrinters`, updating their
    /// cached network addresses while preserving which ones are on. Returns whether one that is on has moved.
    @discardableResult
    func mergeDiscoveredPrinters(_ discovered: [DiscoveredServer]) -> Bool {
        var updated = airPrintPrinters
        var hasMoved = false
        var changed = false

        for item in discovered {
            guard let kind = ClassicPrinterType.from(nbpType: item.type), !isOwnPrinter(item, kind) else { continue }
            let target = "\(item.object):\(item.type)"
            let addr = "\(item.network).\(item.node).\(item.socket)"
            // Two networks can have printers with the same name.
            let elsewhere = Set(discovered.lazy.filter { $0.object == item.object && $0.type == item.type }.map(\.interface))
                .subtracting([item.interface])
            let namesakes = updated.indices.filter {
                let known = updated[$0]
                return known.appleTalkTarget.caseInsensitiveCompare(target) == .orderedSame
                    || (known.displayName.caseInsensitiveCompare(item.object) == .orderedSame && known.printerType == kind)
            }
            // The one known on this network comes first. Without one, the printer has moved here from a network where
            // it no longer answers. Two zones of one network can have printers with the same name, too
            // (*Inside AppleTalk, 2nd Ed.*, Ch. 7). Without a router the zone is "*".
            let onNetwork = namesakes.filter { updated[$0].interface == item.interface }
            let isZoneKnown = !item.zone.isEmpty && item.zone != "*"
            if let existingIdx = onNetwork.first(where: { updated[$0].zone == item.zone })
                ?? onNetwork.first(where: { updated[$0].address == addr })
                ?? onNetwork.first(where: { !isZoneKnown || updated[$0].zone.isEmpty || updated[$0].zone == "*" })
                ?? namesakes.first(where: {
                    updated[$0].interface != item.interface && !elsewhere.contains(updated[$0].interface)
                }) {
                let known = updated[existingIdx]
                if known.address != addr || known.zone != item.zone || known.interface != item.interface {
                    updated[existingIdx].interface = item.interface
                    updated[existingIdx].address = addr
                    updated[existingIdx].zone = item.zone
                    changed = true
                    if known.enabled { hasMoved = true }
                }
            } else {
                updated.append(AirPrintBridgedPrinterConfig(
                    displayName: item.object,
                    appleTalkTarget: target,
                    printerType: kind,
                    zone: item.zone,
                    address: addr,
                    interface: item.interface,
                    enabled: false
                ))
                changed = true
            }
        }

        if changed {
            airPrintPrinters = AirPrintBridgeConfiguration.deduplicateSlugs(updated)
            persistConfig()
        }
        return hasMoved
    }

    func togglePrinter(_ printer: ClassicPrinterType, enabled: Bool) {
        if enabled { enabledPrinters.insert(printer) } else { enabledPrinters.remove(printer) }
        persistConfig()
    }

    /// Makes a change in the list of virtual printers count at once. They start again, because each server takes all
    /// its printers when it starts. Ones that are off start only if the user has `turnedOn` one while AirPrint is on.
    func applyPrinterChange(on networks: AppleTalkNetworks, turnedOn: Bool) {
        let wasOn = isRunning || isStarting
        guard wasOn || turnedOn && (isAirPrintRunning || isAirPrintStarting) else { return }
        guard !enabledPrinterTypes.isEmpty || enableLPR else { return stop() }
        if wasOn {
            stop(persistStop: false)
            if !Self.startsAgainAtLaunch {
                // The web demo saves nothing when it starts by itself, and now there are saved settings.
                autoStart = true
                persistConfig()
            }
        }
        start(on: networks, allowEphemeralPort: wasOn)
    }

    /// The same for the printers that are offered over AirPrint. The jobs that were accepted are printed first.
    func applyAirPrintChange(on networks: AppleTalkNetworks, turnedOn: Bool = false) {
        guard isAirPrintRunning || isAirPrintStarting else {
            if turnedOn, isRunning || isStarting { startAirPrintBridge(on: networks) }
            return
        }
        // The one that waits takes this change too.
        guard airPrintChange == nil else { return }
        let bridge = airPrintRuntime
        airPrintChange = Task { @MainActor [weak self] in
            await self?.finishAirPrintJobs()
            guard let self else { return }
            airPrintChange = nil
            // Nothing to do if the user has stopped it meanwhile.
            guard isAirPrintRunning || isAirPrintStarting, airPrintRuntime === bridge else { return }
            guard !sharedAirPrintPrinters.isEmpty else { return stopAirPrintBridge() }
            stopAirPrintBridge(persistStop: false)
            startAirPrintBridge(on: networks, allowEphemeralPort: true)
        }
    }

    /// Whether a printer that was found is one of our virtual ones, which are in the list already.
    private func isOwnPrinter(_ found: DiscoveredServer, _ type: ClassicPrinterType) -> Bool {
        if type.virtual != nil, found.object == chooserName(of: type) { return true }
        return networkPrinters.contains {
            $0.interface == found.interface && $0.address.network == found.network && $0.address.node == found.node
                && $0.address.socket == found.socket
        }
    }

    func toggleAirPrintPrinter(at index: Int, enabled: Bool) {
        guard index >= 0 && index < airPrintPrinters.count else { return }
        airPrintPrinters[index].enabled = enabled
        persistConfig()
    }

    func addAirPrintPrinter() {
        airPrintDraft = AirPrintPrinterDraft()
        showAirPrintModal = true
    }

    func editSelectedAirPrintPrinter() {
        let index = Int(selectedAirPrintPrinterIndex)
        guard airPrintPrinters.indices.contains(index) else { return }
        let printer = airPrintPrinters[index]
        airPrintDraft = AirPrintPrinterDraft(
            index: index, name: printer.displayName, target: printer.appleTalkTarget, type: printer.printerType,
            color: printer.colorSupported
        )
        showAirPrintModal = true
    }

    /// Puts what the user has typed in the list. Returns whether that printer is shared.
    func saveAirPrintDraft() -> Bool {
        let draft = airPrintDraft
        guard draft.isComplete else { return false }
        let target = draft.target.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAddress = (try? AddressParser.parseAddress(target)) != nil
        let earlier = draft.index.flatMap { airPrintPrinters.indices.contains($0) ? airPrintPrinters[$0] : nil }
        let isSamePlace = earlier?.appleTalkTarget == target
        let printer = AirPrintBridgedPrinterConfig(
            id: earlier?.id,
            displayName: name.isEmpty ? target : name,
            appleTalkTarget: target,
            printerType: draft.type,
            zone: earlier?.zone ?? airPrintZone,
            address: isSamePlace ? earlier?.address ?? "" : isAddress ? target : "",
            interface: isSamePlace ? earlier?.interface ?? "" : "",
            colorSupported: draft.color,
            enabled: earlier?.enabled ?? true
        )
        if let index = draft.index, earlier != nil {
            airPrintPrinters[index] = printer
        } else {
            airPrintPrinters = AirPrintBridgeConfiguration.deduplicateSlugs(airPrintPrinters + [printer])
            selectedAirPrintPrinterIndex = Int32(airPrintPrinters.count - 1)
        }
        persistConfig()
        return printer.enabled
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
            // A chosen printer stays chosen when it isn't listed, which can be while CUPS starts again.
            if self.cupsPrinterName.isEmpty {
                self.cupsPrinterName = printers.first ?? ""
            }
        }
    }

    /// The folder for print jobs, or `nil` if none is set. A typed "~" is the user's home folder.
    var outputDirectoryURL: URL? {
        let path = outputDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    var currentOutputMode: PrintOutputMode? {
        let kind = PrintDestinationKind(rawValue: destinationKind) ?? .savePDF
        switch kind {
        case .savePDF:
            guard let directory = outputDirectoryURL else { return nil }
            return .savePDF(directory: directory)
        case .savePNG:
            guard let directory = outputDirectoryURL else { return nil }
            return .savePNG(directory: directory)
        case .savePostScript:
            guard let directory = outputDirectoryURL else { return nil }
            return .savePostScript(directory: directory)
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

    // MARK: - Starting and Stopping the Virtual Printers

    /// Starts the virtual printers. The servers themselves are started by `serve`, which each
    /// platform has its own version of in `Backends/PrintSharing+Native.swift` and
    /// `WASI/Backends/PrintSharing+WASI.swift`.
    func start(on networks: AppleTalkNetworks, allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""
        let port: UInt16
        do {
            try prepareOutput()
            guard !enabledPrinterTypes.isEmpty || enableLPR else {
                throw StartProblem("Turn on at least one virtual printer or LPR.")
            }
            port = try lprPortForStart(allowEphemeralPort: allowEphemeralPort)
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if Self.startsAgainAtLaunch {
            if !allowEphemeralPort {
                autoStart = true
            }
            persistConfig()
        }
        let configuration = serverConfiguration(lprPort: port)
        printerName = configuration.printerName
        isStarting = true
        statusMessage = "Starting Virtual Printers..."
        runner.start { [self] run in
            try await serve(run, configuration: configuration, networks: networks)
        } ended: { [self] error in
            showStopped()
            if let error {
                errorMessage = PlatinumForm.friendlyError(error)
            }
            statusMessage = errorMessage.isEmpty ? "Virtual Printers are off." : "Virtual Printers stopped."
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        statusMessage = runner.isActive ? "Stopping Virtual Printers..." : "Virtual Printers are off."
        showStopped()
        runner.stop { [self] in statusMessage = "Virtual Printers are off." }
    }

    /// The settings of the virtual printers as the servers take them.
    func serverConfiguration(lprPort: UInt16) -> PrintServerServiceConfiguration {
        PrintServerServiceConfiguration(
            printerName: computerName(),
            alwaysAddsType: true,
            printerTypes: enabledPrinterTypes,
            zone: zone,
            maxConcurrentJobs: maxConcurrentJobs,
            greenBarPaper: imageWriterGreenBar,
            enableLPR: enableLPR,
            lprOnly: enabledPrinterTypes.isEmpty && enableLPR,
            lprBindHost: lprBindHost,
            lprPort: lprPort,
            idleStatus: idleStatus,
            busyStatus: busyStatus
        )
    }

    private func lprPortForStart(allowEphemeralPort: Bool) throws -> UInt16 {
        guard enableLPR else { return LPRConstants.defaultPort }
        if let port = parsedLPRPort { return port }
        guard allowEphemeralPort && lprPort.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            throw StartProblem("Enter a valid LPR TCP port (1–65535).")
        }
        return Self.ephemeralLPRPort
    }

    /// Called by `serve` when the LPR server is up.
    func showLPR(_ server: AnyObject, host: String, port: UInt16) {
        platformRuntime = server
        boundLPRPort = port
        boundLPRAddress = "\(host):\(port)"
    }

    /// Called by `serve` when the AppleTalk printers are up.
    func showPrinters(_ printers: [PAPServerConfiguration], live: @escaping @Sendable () async -> PrinterServers.Snapshot) {
        livePrinters = live
        activePrinterSummary = printers.map(\.printerType.displayName).joined(separator: ", ")
    }

    /// Called by `serve` again and again while the printers run.
    func showNetworks(_ snapshot: PrinterServers.Snapshot) {
        guard livePrinters != nil else { return }
        networks = snapshot.networks
        networkPrinters = snapshot.printers
        showStatus()
    }

    /// Called by `serve` when everything that is enabled is up.
    func showStarted() {
        isStarting = false
        isRunning = true
        showStatus()
    }

    private func showStatus() {
        let place = NetworkInterfaceDisplay.summary(of: networks)
        if activePrinterSummary.isEmpty {
            statusMessage = "Sharing LPR on \(boundLPRAddress)"
        } else if boundLPRAddress.isEmpty {
            statusMessage = "Sharing \(activePrinterSummary) \(place)"
        } else {
            statusMessage = "Sharing \(activePrinterSummary) \(place), LPR on \(boundLPRAddress)"
        }
    }

    private func showStopped() {
        platformRuntime = nil
        livePrinters = nil
        networks = []
        networkPrinters = []
        isStarting = false
        isRunning = false
        boundLPRAddress = ""
        boundLPRPort = 0
        activePrinterSummary = ""
    }

    // MARK: - Stopping the AirPrint Bridge

    // Only the desktop app can start it: `Backends/PrintSharing+Native.swift`.

    func stopAirPrintBridge(persistStop: Bool = true) {
        if persistStop {
            autoStartAirPrint = false
            persistConfig()
        }
        airPrintStatusMessage = airPrintRunner.isActive ? "Stopping AirPrint Bridge..." : "AirPrint Bridge is off."
        showAirPrintStopped()
        airPrintRunner.stop { [self] in airPrintStatusMessage = "AirPrint Bridge is off." }
    }

    func showAirPrintStopped() {
        airPrintRuntime = nil
        isAirPrintStarting = false
        isAirPrintRunning = false
        airPrintBoundAddress = ""
        airPrintBoundPort = 0
    }

    func stopAllPrintServices(persistStop: Bool = true) {
        stop(persistStop: persistStop)
        stopAirPrintBridge(persistStop: persistStop)
    }

    func recordReceivedJob(_ record: ReceivedPrintJobRecord) {
        receivedJobs.insert(record, at: 0)
        if receivedJobs.count > 50 {
            receivedJobs.removeLast(receivedJobs.count - 50)
        }
        // The selected job is now one row further down.
        selectedJobIndex += 1
        if Int(selectedJobIndex) >= receivedJobs.count { selectedJobIndex = -1 }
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
        guard let url = outputDirectoryURL else { return }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        PlatformBridge.openURL(url)
    }

    func clearJobHistory() {
        receivedJobs.removeAll()
        selectedJobIndex = -1
    }
}

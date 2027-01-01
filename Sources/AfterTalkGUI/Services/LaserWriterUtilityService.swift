// LaserWriterUtilityService.swift
// AfterTalkGUI
//
// State & bidirectional PAP execution controller for the Classic Mac Platinum
// LaserWriter Utility window (`LaserWriterUtilityScreen`):
// - Discovered PostScript printer selection (AppleTalk NBP `LaserWriter` + local virtual LaserWriter)
// - Diagnostics query (`product`, `version`, `revision`, `languagelevel`, `pagecount`,
//   `vmstatus`, `dostartpage`, `printername`, live PAP `SendStatus`)
// - Installed font enumeration (`%%?BeginFontListQuery` / `FontDirectory`) + search filter
// - Startup page toggle (`exitserver` + `setdostartpage`)
// - AppleTalk NBP printer rename (`exitserver` + `setprintername`, 31-byte MacRoman validation)
// - Type 1 (`.pfa` / `.pfb`) & Classic Mac `'LWFN'` font downloader (RAM or printer disk)
// - Interactive PostScript `executive` console runner over PAP
//
// Zero `#if os(WASI)` guards: uses `PlatformBridge.makeAppleTalkDatagramIO` and
// `PlatformBridge.chooseOpenURLsAsync` so native macOS/Linux and browser WASI `/demo/`
// execute the exact same live AppleTalk PAP protocol engine.

import Foundation
import CImGui
import SwiftImGui
import AppleTalkCore
import PAPProtocol
import Shared
import Utilities

/// A selectable PostScript printer target shown in the LaserWriter Utility picker.
struct LaserWriterTargetPrinter: Equatable, Identifiable {
    let id: String
    let name: String
    let nbpType: String
    let zone: String
    let address: AppleTalkAddress
    let interface: String
    let isLocalVirtual: Bool

    var addressString: String {
        "\(address.network).\(address.node).\(address.socket)"
    }

    var pickerLabel: String {
        if zone != "*" && !zone.isEmpty {
            return "\(name) (\(addressString), \(zone))"
        }
        return "\(name) (\(addressString))"
    }
}

@MainActor
final class LaserWriterUtilityService {
    /// Starter PostScript diagnostic snippet displayed in the PostScript Console tab.
    static let defaultConsoleSnippet = """
    % Query printer identity, page count & VM
    statusdict begin
      /product where { pop product == } if
      pagecount ==
    end
    vmstatus == == ==   % level used max (bytes)
    flush
    """

    // MARK: - Printer Selection State

    @State var selectedPrinterIndex: Int32 = 0
    var selectedPrinterID: String?
    /// The selected printer as it was last listed.
    private var selectedPrinter: LaserWriterTargetPrinter?
    /// The printer that the Rename window was opened for.
    private(set) var renameTarget: LaserWriterTargetPrinter?

    // MARK: - Diagnostics & Fonts State

    var diagnostics: LaserWriterDiagnostics?
    /// The printer that ``diagnostics`` and ``fonts`` are from.
    private var queriedPrinterID: String?
    var fonts: [String] = []
    @State var fontSearchFilter: String = ""
    @State var selectedFontIndex: Int32 = -1
    /// `0` = Printer RAM (`exitserver`), `1` = Printer Disk (`%disk0%fonts/`).
    @State var fontDestinationIndex: Int32 = 0
    @State var doStartPageToggle: Bool = false

    // MARK: - Rename Modal State

    @State var triggerRenameModal: Bool = false
    @State var renameDraft: String = ""
    @State var renamePasswordDraft: String = "0"
    var renameError: String = ""

    // MARK: - Tabs & PostScript Console State

    /// `0` = Installed Fonts, `1` = PostScript Console.
    @State var selectedTab: Int32 = 0
    @State var consoleInput: String = LaserWriterUtilityService.defaultConsoleSnippet
    @State var consoleOutput: String = ""
    var consoleHasError: Bool = false

    // MARK: - Syntax Highlighting Cache (Light & Dark Platinum)

    private var cachedInputSource: String = ""
    private var cachedInputDarkMode: Bool = false
    private var cachedInputSpans: [CodeEditorSpan] = []

    private var cachedOutputSource: String = ""
    private var cachedOutputDarkMode: Bool = false
    private var cachedOutputSpans: [CodeEditorSpan] = []

    /// Cached real-time PostScript syntax spans for the interactive PostScript Console editor.
    func highlightedInputSpans(for source: String, darkMode: Bool) -> [CodeEditorSpan] {
        if source == cachedInputSource && darkMode == cachedInputDarkMode {
            return cachedInputSpans
        }
        let spans = Self.buildPostScriptSpans(for: source, darkMode: darkMode)
        cachedInputSource = source
        cachedInputDarkMode = darkMode
        cachedInputSpans = spans
        return spans
    }

    /// Cached PostScript syntax spans for the console output well (`%stdout` & `%%[ Error: ... ]%%`).
    func highlightedOutputSpans(for source: String, darkMode: Bool) -> [CodeEditorSpan] {
        if source == cachedOutputSource && darkMode == cachedOutputDarkMode {
            return cachedOutputSpans
        }
        let spans: [CodeEditorSpan]
        if source == "(no output)" {
            spans = [CodeEditorSpan(
                utf8Range: 0..<source.utf8.count,
                color: Self.color(for: .comment, darkMode: darkMode),
                isBold: false
            )]
        } else {
            spans = Self.buildPostScriptSpans(for: source, darkMode: darkMode)
        }
        cachedOutputSource = source
        cachedOutputDarkMode = darkMode
        cachedOutputSpans = spans
        return spans
    }

    private static func buildPostScriptSpans(for source: String, darkMode: Bool) -> [CodeEditorSpan] {
        PostScriptSyntaxHighlighter.tokenize(source).map { tok in
            CodeEditorSpan(
                utf8Range: tok.utf8Range,
                color: color(for: tok.kind, darkMode: darkMode),
                isBold: tok.isBold
            )
        }
    }

    /// High-contrast PostScript syntax palette tuned for Light Platinum (`#FFFFFF`) and
    /// Dark Platinum (`#1B1B1F`), harmonized with AfterTalk's Classic Mac Script Editor.
    private static func color(for kind: PostScriptTokenKind, darkMode: Bool) -> ImU32 {
        if darkMode {
            switch kind {
            case .comment:         return IM_COL32(0x7A, 0xB8, 0x8E) // Soft sage green
            case .errorDiagnostic: return IM_COL32(0xFF, 0x6B, 0x6B) // Bright error coral
            case .string:          return IM_COL32(0xFF, 0x85, 0x7A) // Warm coral
            case .name:            return IM_COL32(0x56, 0xD4, 0xE8) // Bright sky cyan
            case .number:          return IM_COL32(0x7D, 0xE2, 0xB8) // Mint emerald
            case .operator:        return IM_COL32(0x8B, 0xAE, 0xFF) // Crisp periwinkle indigo
            case .delimiter:       return IM_COL32(0xA6, 0xAA, 0xBB) // Cool silver
            case .plain:           return IM_COL32(0xEC, 0xEC, 0xF2) // Crisp off-white
            }
        } else {
            switch kind {
            case .comment:         return IM_COL32(0x2F, 0x6F, 0x4E) // Muted forest slate-green
            case .errorDiagnostic: return IM_COL32(0xB8, 0x1C, 0x1C) // Deep crimson error
            case .string:          return IM_COL32(0xA3, 0x15, 0x15) // Warm crimson
            case .name:            return IM_COL32(0x00, 0x5A, 0x8D) // Platinum royal blue
            case .number:          return IM_COL32(0x09, 0x69, 0x5B) // Deep emerald teal
            case .operator:        return IM_COL32(0x00, 0x00, 0xA8) // Classic Script Editor indigo
            case .delimiter:       return IM_COL32(0x4A, 0x4A, 0x52) // Crisp slate
            case .plain:           return IM_COL32(0x00, 0x00, 0x00) // Black
            }
        }
    }

    // MARK: - Execution & Status State

    var isBusy: Bool = false
    var statusMessage: String = "Select a PostScript printer and click Refresh."
    var errorMessage: String = ""
    var activePrinterAddress: String = ""

    private var activeTask: Task<Void, Never>?

    /// Cancel any in-flight PAP query/admin operation when the window closes or resets.
    func stop() {
        activeTask?.cancel()
        activeTask = nil
        isBusy = false
    }

    /// Build the ordered list of selectable AppleTalk PostScript printers from live NBP
    /// discovery plus any locally hosted virtual LaserWriter running in `PrintSharingService`.
    func availablePrinters(from appState: AppState) -> [LaserWriterTargetPrinter] {
        var result: [LaserWriterTargetPrinter] = []
        var seenAddresses = Set<String>()

        for server in appState.chooserPrinters.printers {
            let kind = ClassicPrinterType.from(nbpType: server.type)
            guard kind == .laserWriter || server.type.caseInsensitiveCompare("LaserWriter") == .orderedSame else {
                continue
            }
            let addr = AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
            let iface = server.interface.isEmpty ? appState.links.defaultInterface : server.interface
            let addrKey = "\(addr.network).\(addr.node).\(addr.socket)|\(iface)"
            guard seenAddresses.insert(addrKey).inserted else { continue }
            result.append(LaserWriterTargetPrinter(
                id: "nbp:\(server.id)",
                name: server.displayName,
                nbpType: server.type,
                zone: server.zone,
                address: addr,
                interface: iface,
                isLocalVirtual: false
            ))
        }

        // Also include AfterTalk's locally hosted virtual LaserWriter when running (for WASI /demo/
        // and self-test workflows even before NBP discovery completes).
        let printing = appState.printSharingService
        // The networks lead to the same printer, so one is enough.
        if printing.isRunning, let printer = printing.networkPrinters.first(where: { $0.printerType == .laserWriter }) {
            let addrKey = "\(printer.address.network).\(printer.address.node).\(printer.address.socket)|\(printer.interface)"
            if seenAddresses.insert(addrKey).inserted {
                result.append(LaserWriterTargetPrinter(
                    id: "local:\(addrKey)",
                    name: printer.printerName,
                    nbpType: PAPConstants.nbpType,
                    zone: printing.zone,
                    address: printer.address,
                    interface: printer.interface,
                    isLocalVirtual: true
                ))
            }
        }

        return result
    }

    /// Resolve the currently selected printer, reconciling `selectedPrinterIndex` and `selectedPrinterID`.
    ///
    /// A printer that left the list is never replaced by another, which Rename or Startup Page would then
    /// change for good. The first printer is selected only while none has been. After a Rename the same
    /// printer comes back with another ID, so it is also found by its address.
    func resolveSelectedPrinter(from printers: [LaserWriterTargetPrinter]) -> LaserWriterTargetPrinter? {
        let index: Int? = if let targetID = selectedPrinterID {
            printers.firstIndex { $0.id == targetID } ?? printers.firstIndex {
                targetID == selectedPrinter?.id && $0.address == selectedPrinter?.address
                    && $0.interface == selectedPrinter?.interface
            }
        } else {
            printers.isEmpty ? nil : 0
        }
        guard let index else {
            selectedPrinterIndex = -1
            // The details of a printer that is gone would look like those of the next one.
            if selectedPrinterID != nil { clearDetails() }
            return nil
        }
        selectedPrinterIndex = Int32(index)
        selectedPrinter = printers[index]
        selectedPrinterID = printers[index].id
        return printers[index]
    }

    private func clearDetails() {
        queriedPrinterID = nil
        diagnostics = nil
        fonts = []
        selectedFontIndex = -1
        doStartPageToggle = false
    }

    /// Select a specific printer from Chooser or Printing Activity and immediately query it.
    func selectPrinter(_ server: DiscoveredServer, appState: AppState) {
        let addr = AppleTalkAddress(network: server.network, node: server.node, socket: server.socket)
        let printers = availablePrinters(from: appState)
        if let idx = printers.firstIndex(where: { $0.address == addr }) {
            selectedPrinterIndex = Int32(idx)
            selectedPrinterID = printers[idx].id
        } else {
            selectedPrinterID = "nbp:\(server.id)"
        }
        refreshAll(appState: appState)
    }

    /// Filtered fonts matching the user's case-insensitive search substring.
    var filteredFonts: [String] {
        let query = fontSearchFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return fonts }
        return fonts.filter { $0.lowercased().contains(query) }
    }

    /// Selected font download destination (`.ram` or `.disk`).
    var selectedFontDestination: PostScriptFontDestination {
        fontDestinationIndex == 1 ? .disk : .ram
    }

    // MARK: - PAP Operations

    private var operationGeneration: UInt64 = 0

    /// Query both full PostScript diagnostics and installed fonts over PAP.
    func refreshAll(appState: AppState) {
        let printers = availablePrinters(from: appState)
        guard let target = resolveSelectedPrinter(from: printers) else {
            errorMessage = ""
            statusMessage = printers.isEmpty
                ? "No AppleTalk PostScript printers found." : "The printer is no longer on the network."
            return
        }
        guard !target.interface.isEmpty else {
            errorMessage = "No active network interface is available."
            statusMessage = "Select an AppleTalk interface in Settings."
            return
        }

        // The printer chosen now may not answer, and must not be shown with the details of another.
        if queriedPrinterID != target.id {
            clearDetails()
            queriedPrinterID = target.id
        }

        let useXPC = appState.shouldUseHelper(forInterface: target.interface)
        activeTask?.cancel()
        operationGeneration &+= 1
        let gen = operationGeneration
        isBusy = true
        errorMessage = ""
        activePrinterAddress = target.addressString
        statusMessage = "Querying \(target.name) over PAP..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (diag, fontList) = try await Self.runPAPSession(
                    target: target,
                    useXPC: useXPC,
                    replySocket: 0x26
                ) { utility in
                    let diag = try await utility.queryDiagnostics()
                    let fonts = (try? await utility.listFonts()) ?? []
                    return (diag, fonts)
                }
                guard !Task.isCancelled, self.operationGeneration == gen else { return }
                self.diagnostics = diag
                self.fonts = fontList
                self.doStartPageToggle = diag.doStartPage ?? false
                self.selectedFontIndex = -1
                self.isBusy = false
                self.errorMessage = ""
                let displayName = (diag.printerName?.isEmpty == false) ? diag.printerName! : target.name
                self.statusMessage = "Queried \(displayName) (\(fontList.count) fonts)."
            } catch is CancellationError {
                if self.operationGeneration == gen { self.isBusy = false }
            } catch {
                guard self.operationGeneration == gen else { return }
                self.isBusy = false
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Query failed."
            }
        }
    }

    /// Toggle the printer's persistent power-on startup page (`setdostartpage`) over PAP.
    func setStartupPage(enabled: Bool, appState: AppState) {
        let printers = availablePrinters(from: appState)
        guard let target = resolveSelectedPrinter(from: printers) else { return }
        guard !target.interface.isEmpty else {
            errorMessage = "No active network interface is available."
            return
        }

        let useXPC = appState.shouldUseHelper(forInterface: target.interface)
        let pw = UInt32(renamePasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        activeTask?.cancel()
        operationGeneration &+= 1
        let gen = operationGeneration
        isBusy = true
        errorMessage = ""
        statusMessage = enabled ? "Enabling startup page on \(target.name)..." : "Disabling startup page on \(target.name)..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let confirmed = try await Self.runPAPSession(
                    target: target,
                    useXPC: useXPC,
                    replySocket: 0x27
                ) { utility in
                    try await utility.setStartupPage(enabled: enabled, password: pw)
                }
                guard !Task.isCancelled, self.operationGeneration == gen else { return }
                self.doStartPageToggle = confirmed
                if var diag = self.diagnostics {
                    diag.doStartPage = confirmed
                    self.diagnostics = diag
                }
                self.isBusy = false
                self.statusMessage = "Startup page \(confirmed ? "enabled" : "disabled") on \(target.name)."
            } catch is CancellationError {
                if self.operationGeneration == gen { self.isBusy = false }
            } catch {
                guard self.operationGeneration == gen else { return }
                self.isBusy = false
                self.doStartPageToggle = self.diagnostics?.doStartPage ?? !enabled
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Could not update startup page."
            }
        }
    }

    /// Open the Classic Mac Platinum Rename Printer modal prefilled with the selected printer's name.
    func beginRename(appState: AppState) {
        let printers = availablePrinters(from: appState)
        guard let target = resolveSelectedPrinter(from: printers) else { return }
        renameTarget = target
        renameDraft = diagnostics?.printerName ?? target.name
        renameError = ""
        triggerRenameModal = true
    }

    /// Validate and execute `statusdict/setprintername` over PAP.
    func submitRename(appState: AppState) -> Bool {
        let candidate = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try LaserWriterPostScriptBuilder.validateNBPPrinterName(candidate)
        } catch {
            renameError = PlatinumForm.friendlyError(error)
            return false
        }

        guard let target = renameTarget else {
            renameError = "No printer selected."
            return false
        }
        guard !target.interface.isEmpty else {
            renameError = "No active network interface is available."
            return false
        }

        let useXPC = appState.shouldUseHelper(forInterface: target.interface)
        let pw = UInt32(renamePasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        renameError = ""
        activeTask?.cancel()
        operationGeneration &+= 1
        let gen = operationGeneration
        isBusy = true
        errorMessage = ""
        statusMessage = "Renaming \(target.name) to \"\(candidate)\"..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Self.runPAPSession(
                    target: target,
                    useXPC: useXPC,
                    replySocket: 0x28
                ) { utility in
                    try await utility.renamePrinter(to: candidate, password: pw)
                }
                guard !Task.isCancelled, self.operationGeneration == gen else { return }
                if var diag = self.diagnostics {
                    diag.printerName = candidate
                    self.diagnostics = diag
                }
                self.isBusy = false
                self.statusMessage = "Renamed printer to \"\(candidate)\"."
            } catch is CancellationError {
                if self.operationGeneration == gen { self.isBusy = false }
            } catch {
                guard self.operationGeneration == gen else { return }
                self.isBusy = false
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Rename failed."
            }
        }
        return true
    }

    /// Prompt the user to choose a `.pfa`, `.pfb`, or Classic Mac `'LWFN'` / MacBinary font file
    /// and download it to the selected printer's RAM or attached font disk over PAP.
    func promptAndDownloadFont(appState: AppState) {
        let printers = availablePrinters(from: appState)
        guard let target = resolveSelectedPrinter(from: printers) else { return }

        PlatformBridge.chooseOpenURLsAsync(
            title: "Download PostScript Font to \(target.name)",
            prompt: "Download",
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: false
        ) { [weak self, weak appState] urls in
            guard let self, let appState, let url = urls.first else { return }
            self.downloadFont(from: url, target: target, appState: appState)
        }
    }

    /// Convert and download a local font file to `target` over PAP.
    func downloadFont(from url: URL, target: LaserWriterTargetPrinter, appState: AppState) {
        let font: ConvertedPostScriptFont
        do {
            font = try PostScriptFontConverter.convertFile(at: url)
        } catch {
            errorMessage = PlatinumForm.friendlyError(error)
            statusMessage = "Could not unpack font file."
            return
        }

        let destination = selectedFontDestination
        let useXPC = appState.shouldUseHelper(forInterface: target.interface)
        let pw = UInt32(renamePasswordDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let fontLabel = font.fontName ?? url.lastPathComponent

        activeTask?.cancel()
        operationGeneration &+= 1
        let gen = operationGeneration
        isBusy = true
        errorMessage = ""
        statusMessage = "Downloading \(fontLabel) to \(destination.displayName)..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updatedFonts = try await Self.runPAPSession(
                    target: target,
                    useXPC: useXPC,
                    replySocket: 0x29
                ) { utility in
                    _ = try await utility.downloadFont(
                        font,
                        destination: destination,
                        password: pw,
                        progress: { [weak self] sent, total in
                            let pct = total > 0 ? Int((Double(sent) / Double(total) * 100.0).rounded()) : 100
                            Task { @MainActor [weak self] in
                                guard let self, self.operationGeneration == gen else { return }
                                self.statusMessage = "Downloading \(fontLabel)... \(pct)%"
                            }
                        }
                    )
                    return try? await utility.listFonts()
                }
                guard !Task.isCancelled, self.operationGeneration == gen else { return }
                if let updatedFonts, !updatedFonts.isEmpty {
                    self.fonts = updatedFonts
                } else if let name = font.fontName, !self.fonts.contains(name) {
                    self.fonts.append(name)
                    self.fonts.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                }
                self.isBusy = false
                self.statusMessage = "Downloaded \(fontLabel) (\(font.sourceFormat.displayName)) to \(destination.displayName)."
            } catch is CancellationError {
                if self.operationGeneration == gen { self.isBusy = false }
            } catch {
                guard self.operationGeneration == gen else { return }
                self.isBusy = false
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "Font download failed."
            }
        }
    }

    /// Execute the current PostScript Console snippet over PAP and capture `%stdout`/`%stderr`.
    func runConsoleSnippet(appState: AppState) {
        let printers = availablePrinters(from: appState)
        guard let target = resolveSelectedPrinter(from: printers) else {
            errorMessage = "Select a PostScript printer first."
            return
        }
        let script = consoleInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !script.isEmpty else {
            errorMessage = "Enter a PostScript expression to execute."
            return
        }
        guard !target.interface.isEmpty else {
            errorMessage = "No active network interface is available."
            return
        }

        let useXPC = appState.shouldUseHelper(forInterface: target.interface)
        activeTask?.cancel()
        operationGeneration &+= 1
        let gen = operationGeneration
        isBusy = true
        errorMessage = ""
        consoleHasError = false
        statusMessage = "Running PostScript snippet on \(target.name)..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let exec = try await Self.runPAPSession(
                    target: target,
                    useXPC: useXPC,
                    replySocket: 0x2A
                ) { utility in
                    try await utility.execute(script)
                }
                guard !Task.isCancelled, self.operationGeneration == gen else { return }
                var combined = ""
                if !exec.stdout.isEmpty {
                    combined += exec.stdout
                }
                if !exec.stderr.isEmpty {
                    if !combined.isEmpty { combined += "\n" }
                    combined += exec.stderr
                }
                self.consoleOutput = combined.isEmpty ? "(no output)" : combined
                self.consoleHasError = exec.hasPostScriptError
                self.isBusy = false
                self.statusMessage = exec.hasPostScriptError
                    ? "PostScript error returned by \(target.name)."
                    : "Executed snippet on \(target.name)."
            } catch is CancellationError {
                if self.operationGeneration == gen { self.isBusy = false }
            } catch {
                guard self.operationGeneration == gen else { return }
                self.isBusy = false
                self.consoleHasError = true
                self.errorMessage = PlatinumForm.friendlyError(error)
                self.statusMessage = "PostScript execution failed."
            }
        }
    }

    /// Seed realistic LaserWriter diagnostics & 35 resident PostScript fonts for offline
    /// headless screenshot capture QA.
    func seedDemoState(printerName: String = "LaserWriter 16/600 PS", address: String = "65280.128.251") {
        let profile = PostScriptPrinterProfile.laserWriter16_600PS
        diagnostics = LaserWriterDiagnostics(
            product: profile.product,
            version: profile.version,
            revision: profile.revision,
            languageLevel: profile.languageLevel,
            pageCount: 14_826,
            vmTotalBytes: 16_777_216,
            vmUsedBytes: 4_194_304,
            vmSaveLevel: 0,
            doStartPage: false,
            printerName: printerName,
            papStatus: "status: idle",
            rawOutput: ""
        )
        fonts = profile.fonts
        doStartPageToggle = false
        activePrinterAddress = address
        consoleOutput = "(LaserWriter 16/600 PS)\n14826\n16777216\n4194304\n0"
        consoleHasError = false
        errorMessage = ""
        statusMessage = "Queried \(printerName) (\(profile.fonts.count) fonts)."
    }

    // MARK: - Shared PAP Transport Session Helper

    private nonisolated static func runPAPSession<T: Sendable>(
        target: LaserWriterTargetPrinter,
        useXPC: Bool,
        replySocket: UInt8,
        operation: @Sendable (LaserWriterUtility) async throws -> T
    ) async throws -> T {
        let io = await MainActor.run {
            PlatformBridge.makeAppleTalkDatagramIO(
                interface: target.interface,
                replySocket: replySocket,
                useXPC: useXPC
            )
        }
        return try await withAppleTalkClient(
            io,
            interface: target.interface,
            replySocket: replySocket,
            setup: AppleTalkClientSetup(probeTimeout: .milliseconds(300))
        ) { client in
            let pap = PAPClient(io: client.io, localSocket: client.socket)
            return try await operation(LaserWriterUtility(client: pap, sls: target.address))
        }
    }
}

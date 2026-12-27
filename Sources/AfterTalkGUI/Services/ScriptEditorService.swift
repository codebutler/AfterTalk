// ScriptEditorService.swift
// AfterTalkGUI
//
// State & execution controller for the Classic Mac OS Platinum Script Editor window:
// - Real-time AppleScript syntax highlighting (cached across frames) using
//   `AppleScriptSyntaxHighlighter` + live `'aete'` dictionaries
// - Syntax checking (`AppleScriptParser.checkSyntax`) with line-level error highlighting
// - Asynchronous script execution via `AppleScriptInterpreter` + `PPCAppleScriptTransport`
//   over AppleTalk ADSP (using Settings interfaces & Helper routing) or Mac OS 9 `eppc://`
// - Cooperative cancellation via the Stop button (`Task.cancel()`)

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPSession
import AppleTalkCore
import AppleScriptEngine
import PPCToolbox
import Shared

/// Target choice displayed in the Script Editor's Target Host dropdown.
struct ScriptEditorTargetChoice: Equatable {
    enum Kind: Equatable {
        case fromScript
        case appleTalkHost(PPCHostEntry)
        case eppcHost(host: String, port: UInt16)
        case customEPPC
    }

    let label: String
    let kind: Kind
}

@MainActor
final class ScriptEditorService {
    /// Default starter AppleScript demonstrating Classic Mac Program Linking, object
    /// specifiers, `whose` filtering, comments, variables, loops, and `log`.
    static let defaultStarterScript = """
    -- Inspect a Classic Mac over Program Linking (ADSP or eppc://)
    (* Set your Target Host above, or add `of machine "Power Mac G4"` *)
    tell application "Finder"
        set osVersion to version
        set diskNames to name of every disk
        log "Finder " & osVersion & " — " & (count of diskNames) & " disk(s)"

        repeat with d in diskNames
            log "  Disk: " & d
        end repeat

        return {finder:osVersion, startup:name of startup disk, disks:diskNames}
    end tell
    """

    // MARK: - Editor & Target State

    @State var scriptText: String = ScriptEditorService.defaultStarterScript
    @State var selectedTargetIndex: Int32 = 0
    @State var customEPPCAddress: String = ""
    @State var selectedBottomTab: Int32 = 0 // 0 = Result, 1 = Event Log

    // MARK: - Execution & Diagnostic State

    @State var isRunning: Bool = false
    @State var resultText: String = ""
    @State var errorMessage: String = ""
    @State var errorLine: Int? = nil
    @State var statusMessage: String = "Ready. Click Check Syntax or Run."
    @State var eventLog: [AppleScriptEventLogEntry] = []
    @State var activeDictionaries: [AETEDictionary] = [PPCBuiltinDictionaries.finder]
    @State var cursorLine: Int = 1
    @State var cursorColumn: Int = 1

    private var runTask: Task<Void, Never>?

    // Cached highlight spans so idle frames perform zero re-tokenization.
    private var cachedHighlightSource: String = ""
    private var cachedHighlightDarkMode: Bool = false
    private var cachedHighlightDictCount: Int = -1
    private var cachedHighlightSpans: [CodeEditorSpan] = []

    // MARK: - Target Picker Choices

    func targetChoices(from ppc: PPCService) -> [ScriptEditorTargetChoice] {
        var choices: [ScriptEditorTargetChoice] = [
            ScriptEditorTargetChoice(label: "From Script (tell ... of machine)", kind: .fromScript)
        ]
        for host in ppc.hosts {
            choices.append(ScriptEditorTargetChoice(
                label: "\(host.name) (\(host.addressString))",
                kind: .appleTalkHost(host)
            ))
        }
        for manual in ppc.manualEPPCHosts {
            let hostStr = manual.ipAddress ?? manual.name
            let portVal = manual.port ?? PPCConstants.defaultEPPCPort
            choices.append(ScriptEditorTargetChoice(
                label: "eppc://\(hostStr):\(portVal)",
                kind: .eppcHost(host: hostStr, port: portVal)
            ))
        }
        if ppc.activeTransportMode == .eppcTCP {
            let trimmed = ppc.eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let portVal = UInt16(ppc.eppcPort) ?? PPCConstants.defaultEPPCPort
            if !trimmed.isEmpty,
               !choices.contains(where: {
                   if case .eppcHost(let h, let p) = $0.kind { return h == trimmed && p == portVal }
                   return false
               }) {
                choices.append(ScriptEditorTargetChoice(
                    label: "eppc://\(trimmed):\(portVal)",
                    kind: .eppcHost(host: trimmed, port: portVal)
                ))
            }
        }
        choices.append(ScriptEditorTargetChoice(label: "Custom eppc:// Host...", kind: .customEPPC))
        return choices
    }

    func activeTargetChoice(from ppc: PPCService) -> ScriptEditorTargetChoice {
        let choices = targetChoices(from: ppc)
        let idx = Int(selectedTargetIndex)
        if idx >= 0 && idx < choices.count {
            return choices[idx]
        }
        return choices[0]
    }

    // MARK: - Real-Time Syntax Highlighting Palette (Light & Dark Platinum)

    func highlightedSpans(for source: String, darkMode: Bool) -> [CodeEditorSpan] {
        let dictCount = activeDictionaries.reduce(0) { $0 + $1.totalEventCount + $1.totalClassCount }
        if source == cachedHighlightSource
            && darkMode == cachedHighlightDarkMode
            && dictCount == cachedHighlightDictCount {
            return cachedHighlightSpans
        }

        let tokens = AppleScriptSyntaxHighlighter.tokenize(source, dictionaries: activeDictionaries)
        let spans = tokens.map { tok in
            CodeEditorSpan(
                utf8Range: tok.utf8Range,
                color: Self.color(for: tok.kind, darkMode: darkMode),
                isBold: tok.isBold
            )
        }

        cachedHighlightSource = source
        cachedHighlightDarkMode = darkMode
        cachedHighlightDictCount = dictCount
        cachedHighlightSpans = spans
        return spans
    }

    /// High-contrast AppleScript syntax palette tuned specifically for Light Platinum (`#FFFFFF`)
    /// and Dark Platinum (`#1B1B1F`), inspired by Classic Mac OS Script Editor formatting.
    private static func color(for kind: AppleScriptHighlightKind, darkMode: Bool) -> ImU32 {
        if darkMode {
            switch kind {
            case .keyword:             return CodeEditorSpan.packColor(r: 0x7A, g: 0xA8, b: 0xFF) // Crisp periwinkle blue
            case .dictionaryTerm:      return CodeEditorSpan.packColor(r: 0x56, g: 0xD4, b: 0xE8) // Bright sky cyan
            case .string:              return CodeEditorSpan.packColor(r: 0xFF, g: 0x85, b: 0x7A) // Warm coral red
            case .number:              return CodeEditorSpan.packColor(r: 0x7D, g: 0xE2, b: 0xB8) // Mint emerald
            case .comment:             return CodeEditorSpan.packColor(r: 0x8E, g: 0x96, b: 0xA4) // Soft cool gray
            case .operatorPunctuation: return CodeEditorSpan.packColor(r: 0xD0, g: 0xD2, b: 0xDC) // Light silver
            case .identifier:          return CodeEditorSpan.packColor(r: 0xB5, g: 0xE8, b: 0x77) // Chartreuse green
            case .plain:               return CodeEditorSpan.packColor(r: 0xEC, g: 0xEC, b: 0xF2)
            }
        } else {
            switch kind {
            case .keyword:             return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0xA8) // Classic Script Editor navy
            case .dictionaryTerm:      return CodeEditorSpan.packColor(r: 0x00, g: 0x5A, b: 0x8D) // Royal blue-teal
            case .string:              return CodeEditorSpan.packColor(r: 0xA3, g: 0x15, b: 0x15) // Deep crimson
            case .number:              return CodeEditorSpan.packColor(r: 0x09, g: 0x69, b: 0x5B) // Deep emerald teal
            case .comment:             return CodeEditorSpan.packColor(r: 0x5C, g: 0x66, b: 0x70) // Muted slate gray
            case .operatorPunctuation: return CodeEditorSpan.packColor(r: 0x33, g: 0x33, b: 0x33) // Charcoal
            case .identifier:          return CodeEditorSpan.packColor(r: 0x38, g: 0x61, b: 0x0B) // Classic variable olive-green
            case .plain:               return CodeEditorSpan.packColor(r: 0x00, g: 0x00, b: 0x00)
            }
        }
    }

    // MARK: - Actions: Check Syntax, Run, Stop

    func checkSyntax() {
        errorMessage = ""
        errorLine = nil

        switch AppleScriptParser.checkSyntax(scriptText) {
        case .success(let program):
            let stmtCount = program.statements.count
            statusMessage = "Syntax OK (\(PlatinumForm.plural(stmtCount, "top-level statement")))."
        case .failure(let err):
            errorMessage = err.localizedDescription
            errorLine = err.location?.line
            statusMessage = "Syntax check failed."
            selectedBottomTab = 0
        }
    }

    func stop() {
        runTask?.cancel()
        runTask = nil
        if isRunning {
            isRunning = false
            statusMessage = "Stopped."
        }
    }

    func runScript(
        ppcService: PPCService,
        defaultInterface: String,
        useHelper: @escaping (String) -> Bool
    ) {
        errorMessage = ""
        errorLine = nil
        resultText = ""

        // Validate syntax upfront for immediate line-accurate feedback
        let program: AppleScriptProgram
        switch AppleScriptParser.checkSyntax(scriptText) {
        case .success(let parsed):
            program = parsed
        case .failure(let err):
            errorMessage = err.localizedDescription
            errorLine = err.location?.line
            statusMessage = "Syntax error."
            selectedBottomTab = 0
            return
        }

        let choice = activeTargetChoice(from: ppcService)
        let auth = ppcService.currentAuth
        let zone = ppcService.zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : ppcService.zone

        var resolvedHost: String?
        var resolvedInterface = defaultInterface
        switch choice.kind {
        case .fromScript:
            resolvedHost = nil
        case .appleTalkHost(let entry):
            resolvedHost = entry.addressString
            resolvedInterface = entry.interface
        case .eppcHost(let host, let port):
            resolvedHost = "eppc://\(host):\(port)"
        case .customEPPC:
            let trimmed = customEPPCAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                resolvedHost = trimmed.lowercased().hasPrefix("eppc://") ? trimmed : "eppc://\(trimmed)"
            }
        }

        let shouldUseXPC = useHelper(resolvedInterface)
        let ifaceCopy = resolvedInterface

        runTask?.cancel()
        isRunning = true
        eventLog = []
        statusMessage = "Running script..."

        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isRunning = false
                self.runTask = nil
            }

            let transport = PPCAppleScriptTransport(
                defaultTarget: PPCAppleScriptDefaultTarget(
                    host: resolvedHost,
                    zone: zone,
                    auth: auth
                ),
                openAppleTalkIO: { replySocket in
                    try await Self.openAppleTalkIO(
                        interface: ifaceCopy,
                        useXPC: shouldUseXPC,
                        replySocket: replySocket
                    )
                }
            )

            do {
                let execResult = try await AppleScriptInterpreter.evaluate(
                    program,
                    transport: transport
                )
                guard !Task.isCancelled else { return }
                self.resultText = execResult.formattedResult.isEmpty ? "(no return value)" : execResult.formattedResult
                self.eventLog = execResult.eventLog
                self.errorMessage = ""
                self.errorLine = nil
                let evCount = execResult.eventLog.count
                self.statusMessage = "Finished (\(PlatinumForm.plural(evCount, "event")))."
            } catch let asErr as AppleScriptError {
                guard !Task.isCancelled else { return }
                if asErr == .cancelled {
                    self.statusMessage = "Stopped."
                } else {
                    self.errorMessage = asErr.localizedDescription
                    self.errorLine = asErr.location?.line
                    self.statusMessage = "Script error (\(asErr.errorNumber))."
                    self.selectedBottomTab = 0
                }
            } catch is CancellationError {
                self.statusMessage = "Stopped."
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Execution failed."
                self.selectedBottomTab = 0
            }
        }
    }

    private static func openAppleTalkIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "(none)" else {
            throw AppleScriptError.transportError(message: "No active AppleTalk interface is configured in Settings -> Network.")
        }
        let transport = try AppleTalkDatagramOpener.resolveTransport(interface: trimmed)
        let runtimeMode: RuntimeMode
        #if os(macOS)
        runtimeMode = useXPC ? .xpc : .standalone
        #else
        _ = useXPC
        runtimeMode = .standalone
        #endif
        let opened = try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: runtimeMode,
            replySocket: replySocket,
            promiscuous: true
        )
        let io = opened.io
        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
            localAddr = AppleTalkAddress(network: acquired.network, node: acquired.node, socket: effectiveSocket)
        } else {
            let net: UInt16 = 65280
            let node = UInt8.random(in: 1...253)
            try await io.setLocalAddress(network: net, node: node)
            localAddr = AppleTalkAddress(network: net, node: node, socket: replySocket)
        }
        return (io, localAddr)
    }
}

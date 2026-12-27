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
    @State var lastResultValue: AppleScriptValue? = nil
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

    // Cached Result pane highlight spans.
    private var cachedResultSource: String = ""
    private var cachedResultDarkMode: Bool = false
    private var cachedResultDictCount: Int = -1
    private var cachedResultSpans: [CodeEditorSpan] = []

    // Cached Event Log formatted text + spans.
    private var cachedEventLogEntries: [AppleScriptEventLogEntry] = []
    private var cachedEventLogDarkMode: Bool = false
    private var cachedEventLogDictCount: Int = -1
    private var cachedEventLogFormatted: (text: String, spans: [CodeEditorSpan]) = ("", [])

    /// Store a structured ``AppleScriptValue`` execution result (and optional newly-loaded
    /// `'aete'` dictionaries) and format ``resultText`` with ``AppleScriptValue/prettyAppleScriptDescription(dictionaries:indentStep:maxInlineWidth:)``.
    func setResult(_ value: AppleScriptValue?, dictionaries: [AETEDictionary]? = nil) {
        if let dictionaries, !dictionaries.isEmpty {
            for dict in dictionaries where !activeDictionaries.contains(dict) {
                activeDictionaries.append(dict)
            }
        }
        lastResultValue = value
        if let value {
            let pretty = value.prettyAppleScriptDescription(dictionaries: activeDictionaries)
            resultText = pretty.isEmpty ? "(no return value)" : pretty
        } else {
            resultText = ""
        }
    }

    /// Re-format ``lastResultValue`` when ``activeDictionaries`` changes so newly loaded
    /// `'aete'` terminology immediately updates class/property/enumerator names in the Result pane.
    func refreshFormattedResult() {
        if let value = lastResultValue {
            let pretty = value.prettyAppleScriptDescription(dictionaries: activeDictionaries)
            resultText = pretty.isEmpty ? "(no return value)" : pretty
        }
    }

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

    /// Cached real-time AppleScript syntax spans for the **Result** pane, sharing the exact
    /// Light Platinum and Dark Platinum palette used by the Script Editor.
    func highlightedResultSpans(for source: String, darkMode: Bool) -> [CodeEditorSpan] {
        let dictCount = activeDictionaries.reduce(0) { $0 + $1.totalEventCount + $1.totalClassCount }
        if source == cachedResultSource
            && darkMode == cachedResultDarkMode
            && dictCount == cachedResultDictCount {
            return cachedResultSpans
        }

        let spans: [CodeEditorSpan]
        if source == "(no return value)" {
            spans = [CodeEditorSpan(
                utf8Range: 0..<source.utf8.count,
                color: Self.color(for: .comment, darkMode: darkMode),
                isBold: false
            )]
        } else {
            let tokens = AppleScriptSyntaxHighlighter.tokenize(source, dictionaries: activeDictionaries)
            spans = tokens.map { tok in
                CodeEditorSpan(
                    utf8Range: tok.utf8Range,
                    color: Self.color(for: tok.kind, darkMode: darkMode),
                    isBold: tok.isBold
                )
            }
        }

        cachedResultSource = source
        cachedResultDarkMode = darkMode
        cachedResultDictCount = dictCount
        cachedResultSpans = spans
        return spans
    }

    /// Build and cache the formatted, syntax-colored **Event Log** document with clean
    /// 4-space indentation for multi-line reply & `log` payloads and subtle role tints
    /// (`→` sent, `←` reply, `log`, `aete`, `×` error) legible in Light & Dark Platinum.
    func formattedEventLog(darkMode: Bool) -> (text: String, spans: [CodeEditorSpan]) {
        let dictCount = activeDictionaries.reduce(0) { $0 + $1.totalEventCount + $1.totalClassCount }
        if eventLog == cachedEventLogEntries
            && darkMode == cachedEventLogDarkMode
            && dictCount == cachedEventLogDictCount {
            return cachedEventLogFormatted
        }

        let formatted = Self.buildFormattedEventLog(
            entries: eventLog,
            dictionaries: activeDictionaries,
            darkMode: darkMode
        )

        cachedEventLogEntries = eventLog
        cachedEventLogDarkMode = darkMode
        cachedEventLogDictCount = dictCount
        cachedEventLogFormatted = formatted
        return formatted
    }

    /// Pure formatter assembling event log lines and color spans (shared & testable).
    static func buildFormattedEventLog(
        entries: [AppleScriptEventLogEntry],
        dictionaries: [AETEDictionary],
        darkMode: Bool
    ) -> (text: String, spans: [CodeEditorSpan]) {
        let tsColor = color(for: .comment, darkMode: darkMode)
        let plainColor = color(for: .plain, darkMode: darkMode)
        let sentColor = darkMode
            ? CodeEditorSpan.packColor(r: 0x7A, g: 0xA8, b: 0xFF)
            : CodeEditorSpan.packColor(r: 0x00, g: 0x44, b: 0xAA)
        let replyColor = darkMode
            ? CodeEditorSpan.packColor(r: 0x5C, g: 0xD6, b: 0xA8)
            : CodeEditorSpan.packColor(r: 0x00, g: 0x6B, b: 0x4F)
        let logBadgeColor = darkMode
            ? CodeEditorSpan.packColor(r: 0xE8, g: 0xC4, b: 0x68)
            : CodeEditorSpan.packColor(r: 0x7A, g: 0x54, b: 0x00)
        let dictColor = color(for: .dictionaryTerm, darkMode: darkMode)
        let errorColor = darkMode
            ? CodeEditorSpan.packColor(r: 0xFF, g: 0x7B, b: 0x7B)
            : CodeEditorSpan.packColor(r: 0xB0, g: 0x00, b: 0x00)

        var text = ""
        var spans: [CodeEditorSpan] = []
        var byteOffset = 0

        func appendText(_ chunk: String, color: ImU32, isBold: Bool = false) {
            let count = chunk.utf8.count
            guard count > 0 else { return }
            text += chunk
            spans.append(CodeEditorSpan(utf8Range: byteOffset..<(byteOffset + count), color: color, isBold: isBold))
            byteOffset += count
        }

        func appendHighlighted(_ snippet: String) {
            guard !snippet.isEmpty else { return }
            let base = byteOffset
            text += snippet
            let tokens = AppleScriptSyntaxHighlighter.tokenize(snippet, dictionaries: dictionaries)
            for tok in tokens {
                let lo = base + tok.utf8Range.lowerBound
                let hi = base + tok.utf8Range.upperBound
                spans.append(CodeEditorSpan(
                    utf8Range: lo..<hi,
                    color: Self.color(for: tok.kind, darkMode: darkMode),
                    isBold: tok.isBold
                ))
            }
            byteOffset += snippet.utf8.count
        }

        func appendIndentedHighlightedBlock(_ block: String, indent: String = "    ") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false)
            // Tokenize the full block once so multi-line constructs stay consistent, then map per line.
            let fullTokens = AppleScriptSyntaxHighlighter.tokenize(block, dictionaries: dictionaries)
            var lineStartInBlock = 0
            var tokenCursor = 0

            for (idx, subLine) in lines.enumerated() {
                let lineStr = String(subLine)
                let lineLen = lineStr.utf8.count
                let lineRange = lineStartInBlock..<(lineStartInBlock + lineLen)

                appendText(indent, color: plainColor)

                let lineBase = byteOffset
                text += lineStr
                while tokenCursor < fullTokens.count && fullTokens[tokenCursor].utf8Range.upperBound <= lineRange.lowerBound {
                    tokenCursor += 1
                }
                var t = tokenCursor
                while t < fullTokens.count {
                    let tok = fullTokens[t]
                    if tok.utf8Range.lowerBound >= lineRange.upperBound { break }
                    let lo = max(tok.utf8Range.lowerBound, lineRange.lowerBound)
                    let hi = min(tok.utf8Range.upperBound, lineRange.upperBound)
                    if hi > lo {
                        let outLo = lineBase + (lo - lineRange.lowerBound)
                        let outHi = lineBase + (hi - lineRange.lowerBound)
                        spans.append(CodeEditorSpan(
                            utf8Range: outLo..<outHi,
                            color: Self.color(for: tok.kind, darkMode: darkMode),
                            isBold: tok.isBold
                        ))
                    }
                    if tok.utf8Range.upperBound <= lineRange.upperBound {
                        tokenCursor = t + 1
                    }
                    t += 1
                }
                byteOffset += lineLen

                if idx + 1 < lines.count {
                    appendText("\n", color: plainColor)
                }
                lineStartInBlock += lineLen + 1 // +1 for '\n'
            }
        }

        for (index, entry) in entries.enumerated() {
            if index > 0 {
                appendText("\n", color: plainColor)
            }

            // Timestamp prefix
            appendText("[\(entry.timestamp)] ", color: tsColor)

            switch entry.kind {
            case .tell:
                appendHighlighted(entry.summary)
                if !entry.detail.isEmpty {
                    appendText(" — \(entry.detail)", color: tsColor)
                }

            case .dictionaryLoaded:
                appendText("aete ", color: dictColor, isBold: true)
                appendText(entry.summary, color: plainColor)
                if !entry.detail.isEmpty {
                    appendText(" — \(entry.detail)", color: tsColor)
                }

            case .appleEventSent:
                appendText("→ ", color: sentColor, isBold: true)
                let cleanSummary = entry.summary.hasPrefix("send ")
                    ? String(entry.summary.dropFirst(5))
                    : entry.summary
                appendText(cleanSummary, color: sentColor)
                if !entry.detail.isEmpty {
                    if entry.detail.contains("\n") {
                        appendText("\n", color: plainColor)
                        appendIndentedHighlightedBlock(entry.detail)
                    } else {
                        appendText("  ", color: plainColor)
                        // Style leading 4CC parameter keywords like `'----': ` separately so `--` inside
                        // `'----'` is never misread by the AppleScript lexer as a `--` line comment.
                        if entry.detail.hasPrefix("'"),
                           let colonRange = entry.detail.range(of: "': ") {
                            let kwPrefix = String(entry.detail[..<colonRange.upperBound])
                            let valuePart = String(entry.detail[colonRange.upperBound...])
                            appendText(kwPrefix, color: tsColor)
                            appendHighlighted(valuePart)
                        } else {
                            appendHighlighted(entry.detail)
                        }
                    }
                }

            case .appleEventReply:
                appendText("← ", color: replyColor, isBold: true)
                if entry.summary.hasPrefix("reply -> ") {
                    let payload = String(entry.summary.dropFirst("reply -> ".count))
                    appendHighlighted(payload)
                } else if entry.summary == "reply" && !entry.detail.isEmpty {
                    if entry.detail.contains("\n") {
                        appendText("reply:", color: replyColor)
                        appendText("\n", color: plainColor)
                        appendIndentedHighlightedBlock(entry.detail)
                    } else {
                        appendHighlighted(entry.detail)
                    }
                } else {
                    appendText(entry.summary, color: replyColor)
                    if !entry.detail.isEmpty && entry.detail != entry.summary {
                        if entry.detail.contains("\n") {
                            appendText("\n", color: plainColor)
                            appendIndentedHighlightedBlock(entry.detail)
                        } else {
                            appendText("  ", color: plainColor)
                            appendHighlighted(entry.detail)
                        }
                    }
                }

            case .log:
                appendText("log ", color: logBadgeColor, isBold: true)
                if entry.summary == "log" && !entry.detail.isEmpty {
                    if entry.detail.contains("\n") {
                        appendText("\n", color: plainColor)
                        appendIndentedHighlightedBlock(entry.detail)
                    } else {
                        appendHighlighted(entry.detail)
                    }
                } else if entry.summary.hasPrefix("(* ") && entry.summary.hasSuffix(" *)") {
                    let inner = String(entry.summary.dropFirst(3).dropLast(3))
                    appendText(inner, color: plainColor)
                } else {
                    appendText(entry.summary, color: plainColor)
                    if !entry.detail.isEmpty {
                        if entry.detail.contains("\n") {
                            appendText("\n", color: plainColor)
                            appendIndentedHighlightedBlock(entry.detail)
                        } else {
                            appendText(" — ", color: tsColor)
                            appendHighlighted(entry.detail)
                        }
                    }
                }

            case .error:
                appendText("× ", color: errorColor, isBold: true)
                appendText(entry.summary, color: errorColor, isBold: true)
                if !entry.detail.isEmpty {
                    if entry.detail.contains("\n") {
                        appendText("\n", color: plainColor)
                        for line in entry.detail.split(separator: "\n", omittingEmptySubsequences: false) {
                            appendText("    \(line)\n", color: errorColor)
                        }
                        if text.hasSuffix("\n") {
                            // Keep consistent newline handling between entries
                            text.removeLast()
                            byteOffset -= 1
                            if let last = spans.last, last.utf8Range.upperBound == byteOffset + 1 {
                                spans[spans.count - 1] = CodeEditorSpan(
                                    utf8Range: last.utf8Range.lowerBound..<byteOffset,
                                    color: last.color,
                                    isBold: last.isBold
                                )
                            }
                        }
                    } else {
                        appendText(" — \(entry.detail)", color: errorColor)
                    }
                }
            }
        }

        return (text, spans)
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
        lastResultValue = nil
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
                self.setResult(execResult.value, dictionaries: execResult.dictionaries)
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
        #if os(WASI)
        throw AppleScriptError.transportError(message: "Remote AppleTalk script targets require the native desktop app; local Pure-Swift evaluation works directly in the browser.")
        #else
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
        #endif
    }
}

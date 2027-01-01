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

        /// Whether both stand for the same target. A Mac stays the same one when a later scan
        /// describes it a little differently.
        func isSameTarget(as other: Kind) -> Bool {
            if case .appleTalkHost(let mine) = self, case .appleTalkHost(let theirs) = other {
                return mine.id == theirs.id
            }
            return self == other
        }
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
    /// The target that the user picked. It is kept as such and not as a position in the menu,
    /// which changes with every scan for Macs.
    @State var target: ScriptEditorTargetChoice.Kind = .fromScript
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
        // The picked target stays in the menu also when the last scan missed it.
        if target != .customEPPC, !choices.contains(where: { $0.kind.isSameTarget(as: target) }) {
            switch target {
            case .appleTalkHost(let host):
                choices.append(ScriptEditorTargetChoice(
                    label: "\(host.name) (\(host.addressString))",
                    kind: target
                ))
            case .eppcHost(let host, let port):
                choices.append(ScriptEditorTargetChoice(label: "eppc://\(host):\(port)", kind: target))
            case .fromScript, .customEPPC:
                break
            }
        }
        choices.append(ScriptEditorTargetChoice(label: "Custom eppc:// Host...", kind: .customEPPC))
        return choices
    }

    func activeTargetChoice(from ppc: PPCService) -> ScriptEditorTargetChoice {
        let choices = targetChoices(from: ppc)
        return choices.first { $0.kind.isSameTarget(as: target) } ?? choices[0]
    }

    /// The picked target as a position in `choices`, for the target menu.
    func targetIndex(in choices: [ScriptEditorTargetChoice]) -> Binding<Int32> {
        Binding(
            get: { [self] in
                Int32(choices.firstIndex { $0.kind.isSameTarget(as: target) } ?? 0)
            },
            set: { [self] index in
                guard choices.indices.contains(Int(index)) else { return }
                target = choices[Int(index)].kind
            }
        )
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
            ? IM_COL32(0x7A, 0xA8, 0xFF)
            : IM_COL32(0x00, 0x44, 0xAA)
        let replyColor = darkMode
            ? IM_COL32(0x5C, 0xD6, 0xA8)
            : IM_COL32(0x00, 0x6B, 0x4F)
        let logBadgeColor = darkMode
            ? IM_COL32(0xE8, 0xC4, 0x68)
            : IM_COL32(0x7A, 0x54, 0x00)
        let dictColor = color(for: .dictionaryTerm, darkMode: darkMode)
        let errorColor = darkMode
            ? IM_COL32(0xFF, 0x7B, 0x7B)
            : IM_COL32(0xB0, 0x00, 0x00)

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
            case .keyword:             return IM_COL32(0x7A, 0xA8, 0xFF) // Crisp periwinkle blue
            case .dictionaryTerm:      return IM_COL32(0x56, 0xD4, 0xE8) // Bright sky cyan
            case .string:              return IM_COL32(0xFF, 0x85, 0x7A) // Warm coral red
            case .number:              return IM_COL32(0x7D, 0xE2, 0xB8) // Mint emerald
            case .comment:             return IM_COL32(0x8E, 0x96, 0xA4) // Soft cool gray
            case .operatorPunctuation: return IM_COL32(0xD0, 0xD2, 0xDC) // Light silver
            case .identifier:          return IM_COL32(0xB5, 0xE8, 0x77) // Chartreuse green
            case .plain:               return IM_COL32(0xEC, 0xEC, 0xF2)
            }
        } else {
            switch kind {
            case .keyword:             return IM_COL32(0x00, 0x00, 0xA8) // Classic Script Editor navy
            case .dictionaryTerm:      return IM_COL32(0x00, 0x5A, 0x8D) // Royal blue-teal
            case .string:              return IM_COL32(0xA3, 0x15, 0x15) // Deep crimson
            case .number:              return IM_COL32(0x09, 0x69, 0x5B) // Deep emerald teal
            case .comment:             return IM_COL32(0x5C, 0x66, 0x70) // Muted slate gray
            case .operatorPunctuation: return IM_COL32(0x33, 0x33, 0x33) // Charcoal
            case .identifier:          return IM_COL32(0x38, 0x61, 0x0B) // Classic variable olive-green
            case .plain:               return IM_COL32(0x00, 0x00, 0x00)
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
                + (program.uncheckedNote.map { " \($0)." } ?? "")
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
        /// The machines that the user name and password are for, in the ways that a script can name them.
        var credentialHosts: [(machine: String, zone: String)] = []
        func addCredentialHost(_ entry: PPCHostEntry) {
            credentialHosts = [(entry.addressString, "*"), (entry.name, entry.zone), (entry.name, zone)]
        }
        switch choice.kind {
        case .fromScript:
            resolvedHost = nil
            // The script names its machines itself. The password was entered for the one in Program Linking.
            if ppcService.activeTransportMode == .appleTalk {
                if let entry = ppcService.selectedHost { addCredentialHost(entry) }
            } else {
                let host = ppcService.eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
                if !host.isEmpty { credentialHosts = [("eppc://\(host):\(ppcService.eppcPort)", "*")] }
            }
        case .appleTalkHost(let entry):
            addCredentialHost(entry)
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

        if let resolvedHost,
           resolvedHost.lowercased().hasPrefix("eppc://"),
           let reason = PlatformBridge.validateTCPUDPAddress(resolvedHost) {
            errorMessage = reason
            statusMessage = "Connection blocked."
            selectedBottomTab = 0
            return
        }

        let shouldUseXPC = useHelper(resolvedInterface)
        let ifaceCopy = resolvedInterface
        let hostsWithCredentials = credentialHosts

        runTask?.cancel()
        runGeneration &+= 1
        let gen = runGeneration
        isRunning = true
        eventLog = []
        statusMessage = "Running script..."

        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.runGeneration == gen {
                    self.isRunning = false
                    self.runTask = nil
                }
            }

            let transport = PPCAppleScriptTransport(
                defaultTarget: PPCAppleScriptDefaultTarget(
                    host: resolvedHost,
                    zone: zone,
                    auth: auth,
                    credentialHosts: hostsWithCredentials
                ),
                openAppleTalk: { replySocket, setup in
                    try await PlatformBridge.openPPCClient(
                        interface: ifaceCopy,
                        useXPC: shouldUseXPC,
                        replySocket: replySocket,
                        setup: setup
                    )
                },
                openEPPCStream: { host, port in
                    try await PlatformBridge.openEPPCByteStream(host: host, port: port)
                }
            )

            let report = await AppleScriptInterpreter.report(program, transport: transport)
            // After an error or Stop too: the log shows which commands the remote Mac already got.
            if self.runGeneration == gen {
                self.eventLog = report.eventLog
            }
            do {
                let execResult = try report.outcome.get()
                guard !Task.isCancelled, self.runGeneration == gen else { return }
                self.setResult(execResult.value, dictionaries: execResult.dictionaries)
                self.errorMessage = ""
                self.errorLine = nil
                let evCount = execResult.eventLog.count
                self.statusMessage = "Finished (\(PlatinumForm.plural(evCount, "event")))."
            } catch let asErr as AppleScriptError {
                guard !Task.isCancelled, self.runGeneration == gen else { return }
                if asErr == .cancelled {
                    self.statusMessage = "Stopped."
                } else {
                    self.errorMessage = asErr.localizedDescription
                    self.errorLine = asErr.location?.line
                    self.statusMessage = "Script error (\(asErr.errorNumber))."
                    self.selectedBottomTab = 0
                }
            } catch is CancellationError {
                if self.runGeneration == gen {
                    self.statusMessage = "Stopped."
                }
            } catch {
                guard !Task.isCancelled, self.runGeneration == gen else { return }
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Execution failed."
                self.selectedBottomTab = 0
            }
        }
    }

    private var runGeneration: UInt64 = 0
}

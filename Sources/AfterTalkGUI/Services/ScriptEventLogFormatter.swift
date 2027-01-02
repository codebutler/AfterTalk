// ScriptEventLogFormatter.swift
// AfterTalkGUI

import AppleScriptEngine
import Foundation
import PPCToolbox
import SwiftImGui

/// Builds the text of the Script Editor's Event Log, with the color of each part.
@MainActor
struct ScriptEventLogFormatter {
    private(set) var text = ""
    private(set) var spans: [CodeEditorSpan] = []
    private var byteOffset = 0

    private let dictionaries: [AETEDictionary]
    private let darkMode: Bool
    private let tsColor: ImU32
    private let plainColor: ImU32
    private let sentColor: ImU32
    private let replyColor: ImU32
    private let logBadgeColor: ImU32
    private let dictColor: ImU32
    private let errorColor: ImU32

    init(dictionaries: [AETEDictionary], darkMode: Bool) {
        self.dictionaries = dictionaries
        self.darkMode = darkMode
        tsColor = ScriptEditorService.color(for: .comment, darkMode: darkMode)
        plainColor = ScriptEditorService.color(for: .plain, darkMode: darkMode)
        sentColor = darkMode
            ? IM_COL32(0x7A, 0xA8, 0xFF)
            : IM_COL32(0x00, 0x44, 0xAA)
        replyColor = darkMode
            ? IM_COL32(0x5C, 0xD6, 0xA8)
            : IM_COL32(0x00, 0x6B, 0x4F)
        logBadgeColor = darkMode
            ? IM_COL32(0xE8, 0xC4, 0x68)
            : IM_COL32(0x7A, 0x54, 0x00)
        dictColor = ScriptEditorService.color(for: .dictionaryTerm, darkMode: darkMode)
        errorColor = darkMode
            ? IM_COL32(0xFF, 0x7B, 0x7B)
            : IM_COL32(0xB0, 0x00, 0x00)
    }

    mutating func append(_ entry: AppleScriptEventLogEntry) {
        if !text.isEmpty {
            appendText("\n", color: plainColor)
        }
        appendText("[\(entry.timestamp)] ", color: tsColor)
        switch entry.kind {
        case .tell: appendTell(entry)
        case .dictionaryLoaded: appendLoadedDictionary(entry)
        case .appleEventSent: appendSentEvent(entry)
        case .appleEventReply: appendReply(entry)
        case .log: appendLog(entry)
        case .error: appendError(entry)
        }
    }

    // MARK: - Kinds of entries

    private mutating func appendTell(_ entry: AppleScriptEventLogEntry) {
        appendHighlighted(entry.summary)
        if !entry.detail.isEmpty {
            appendText(" — \(entry.detail)", color: tsColor)
        }
    }

    private mutating func appendLoadedDictionary(_ entry: AppleScriptEventLogEntry) {
        appendText("aete ", color: dictColor, isBold: true)
        appendText(entry.summary, color: plainColor)
        if !entry.detail.isEmpty {
            appendText(" — \(entry.detail)", color: tsColor)
        }
    }

    private mutating func appendSentEvent(_ entry: AppleScriptEventLogEntry) {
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
    }

    private mutating func appendReply(_ entry: AppleScriptEventLogEntry) {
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
    }

    private mutating func appendLog(_ entry: AppleScriptEventLogEntry) {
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
    }

    private mutating func appendError(_ entry: AppleScriptEventLogEntry) {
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

    // MARK: - Pieces of text

    private mutating func appendText(_ chunk: String, color: ImU32, isBold: Bool = false) {
        let count = chunk.utf8.count
        guard count > 0 else { return }
        text += chunk
        spans.append(CodeEditorSpan(utf8Range: byteOffset..<(byteOffset + count), color: color, isBold: isBold))
        byteOffset += count
    }

    private mutating func appendHighlighted(_ snippet: String) {
        guard !snippet.isEmpty else { return }
        let base = byteOffset
        text += snippet
        let tokens = AppleScriptSyntaxHighlighter.tokenize(snippet, dictionaries: dictionaries)
        for tok in tokens {
            let lo = base + tok.utf8Range.lowerBound
            let hi = base + tok.utf8Range.upperBound
            spans.append(CodeEditorSpan(
                utf8Range: lo..<hi,
                color: ScriptEditorService.color(for: tok.kind, darkMode: darkMode),
                isBold: tok.isBold
            ))
        }
        byteOffset += snippet.utf8.count
    }

    private mutating func appendIndentedHighlightedBlock(_ block: String, indent: String = "    ") {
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
                        color: ScriptEditorService.color(for: tok.kind, darkMode: darkMode),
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
}

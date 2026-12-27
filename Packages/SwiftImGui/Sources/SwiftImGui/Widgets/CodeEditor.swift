// CodeEditor.swift
// SwiftImGui
//
// Reusable declarative syntax-highlighted multiline code editor widget backed by
// Dear ImGui's native InputTextMultiline editing engine (smooth typing, IME,
// selection, copy/paste, Tab input, undo/redo, vertical & horizontal scrolling)
// with a pixel-exact colored token overlay drawn onto the editor's child draw list.

import CImGui
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WASILibc)
import WASILibc
#endif

/// A single styled UTF-8 byte span produced by a syntax highlighter for ``SyntaxHighlightedCodeEditor``.
public struct CodeEditorSpan: Equatable, Sendable {
    /// Half-open UTF-8 byte range within the editor's source text.
    public let utf8Range: Range<Int>
    /// Packed RGBA color (`IM_COL32(r, g, b, a)`).
    public let color: ImU32
    /// When `true`, renders with a subtle 0.6px horizontal faux-bold pass that preserves
    /// exact glyph advance widths (keeping cursor and selection geometry pixel-aligned).
    public let isBold: Bool

    /// Create a syntax-colored span.
    public init(utf8Range: Range<Int>, color: ImU32, isBold: Bool = false) {
        self.utf8Range = utf8Range
        self.color = color
        self.isBold = isBold
    }

    /// Pack 8-bit RGB(A) channels into Dear ImGui's `ImU32` format (`r | g<<8 | b<<16 | a<<24`).
    public static func packColor(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> ImU32 {
        ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(a) << 24)
    }
}

/// Live 1-based cursor position and selection state reported by ``SyntaxHighlightedCodeEditor``.
public struct CodeEditorCursorInfo: Equatable, Sendable {
    /// 1-based line number of the text caret.
    public let line: Int
    /// 1-based column number (UTF-8 characters from line start) of the text caret.
    public let column: Int
    /// True when the editor currently has a non-empty text selection.
    public let hasSelection: Bool

    /// Create cursor info.
    public init(line: Int, column: Int, hasSelection: Bool = false) {
        self.line = line
        self.column = column
        self.hasSelection = hasSelection
    }
}

/// Internal line/span geometry helpers exposed `package`-internally / publicly for unit testing.
public enum CodeEditorLayout {
    /// Compute the UTF-8 byte range of each line (excluding `\n`, stripping trailing `\r`) in `bytes`.
    public static func lineRanges(in bytes: [UInt8]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var lineStart = 0
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x0A { // '\n'
                let lineEnd = (i > lineStart && bytes[i - 1] == 0x0D) ? (i - 1) : i
                ranges.append(lineStart..<lineEnd)
                lineStart = i + 1
            }
            i += 1
        }
        let tailEnd = (bytes.count > lineStart && bytes[bytes.count - 1] == 0x0D) ? (bytes.count - 1) : bytes.count
        ranges.append(lineStart..<tailEnd)
        return ranges
    }

    /// Compute 1-based `(line, column)` from a UTF-8 byte offset inside `text`.
    public static func lineAndColumn(forByteOffset offset: Int, in text: String) -> (line: Int, column: Int) {
        let clamped = max(0, min(offset, text.utf8.count))
        var line = 1
        var col = 1
        var seen = 0
        for byte in text.utf8 {
            if seen >= clamped { break }
            if byte == 0x0A {
                line += 1
                col = 1
            } else if (byte & 0xC0) != 0x80 {
                // Count leading UTF-8 bytes so multi-byte glyphs (≠, ≤, ≥, ¬) count as 1 column
                col += 1
            }
            seen += 1
        }
        return (line, col)
    }

    /// Split syntax-colored spans cleanly across line boundaries so multi-line block comments
    /// (`(* ... *)`) render accurately on every visible line.
    public static func spansForLine(
        lineRange: Range<Int>,
        allSpans: [CodeEditorSpan],
        startSpanIndex: inout Int
    ) -> [CodeEditorSpan] {
        // Advance past spans ending before this line
        while startSpanIndex < allSpans.count && allSpans[startSpanIndex].utf8Range.upperBound <= lineRange.lowerBound {
            startSpanIndex += 1
        }
        var result: [CodeEditorSpan] = []
        var idx = startSpanIndex
        while idx < allSpans.count {
            let span = allSpans[idx]
            if span.utf8Range.lowerBound >= lineRange.upperBound {
                break
            }
            let lo = max(span.utf8Range.lowerBound, lineRange.lowerBound)
            let hi = min(span.utf8Range.upperBound, lineRange.upperBound)
            if hi > lo {
                result.append(CodeEditorSpan(utf8Range: lo..<hi, color: span.color, isBold: span.isBold))
            }
            // Only advance startSpanIndex past spans that do not extend onto subsequent lines
            if span.utf8Range.upperBound <= lineRange.upperBound {
                startSpanIndex = idx + 1
            }
            idx += 1
        }
        return result
    }
}

/// A reusable declarative multiline code editor with real-time syntax highlighting.
///
/// Uses Dear ImGui's native `InputTextMultiline` with transparent text ink (`alpha = 0`) so
/// typing, IME, selection highlights, blinking cursor, copy/paste, Tab indentation, undo/redo,
/// focus rings, and Platinum CDEF 24 scrollbars work natively, while overlaying syntax-colored
/// spans at the exact pixel coordinates of the editor's child window draw list.
public struct SyntaxHighlightedCodeEditor: UIComponent {
    private let label: String
    private let text: Binding<String>
    private var bufferSize: Int
    private var size: ImVec2
    private var flags: ImGuiInputTextFlags
    private var highlight: (String) -> [CodeEditorSpan]
    private var errorLine: Int?
    private var errorHighlightColor: ImU32?
    private var onChange: ((String) -> Void)?
    private var onCursorChange: ((CodeEditorCursorInfo) -> Void)?

    /// Creates a syntax-highlighted multiline code editor.
    /// - Parameters:
    ///   - label: ImGui widget label/ID (e.g. `"##script_editor"`).
    ///   - text: Binding to the editable script source string.
    ///   - size: Widget dimensions (width, height).
    ///   - bufferSize: Internal UTF-8 edit buffer capacity in bytes (default 65,536).
    ///   - flags: ImGui `InputTextFlags` (defaults to `AllowTabInput`).
    ///   - highlight: Closure returning UTF-8 byte spans with packed `ImU32` colors for the current text.
    public init(
        _ label: String,
        text: Binding<String>,
        size: ImVec2 = ImVec2(0, 0),
        bufferSize: Int = 65_536,
        flags: ImGuiInputTextFlags = ImGuiInputTextFlags(ImGuiInputTextFlags_AllowTabInput.rawValue),
        highlight: @escaping (String) -> [CodeEditorSpan]
    ) {
        self.label = label
        self.text = text
        self.size = size
        self.bufferSize = bufferSize
        self.flags = flags
        self.highlight = highlight
    }

    /// Highlight a specific 1-based line (e.g. syntax or runtime error location).
    public func errorLine(_ line: Int?, color: ImU32? = nil) -> SyntaxHighlightedCodeEditor {
        var copy = self
        copy.errorLine = line
        copy.errorHighlightColor = color
        return copy
    }

    /// Called whenever the user modifies the text buffer.
    public func onChange(_ handler: @escaping (String) -> Void) -> SyntaxHighlightedCodeEditor {
        var copy = self
        copy.onChange = handler
        return copy
    }

    /// Called while the editor is focused with the active 1-based cursor line and column.
    public func onCursorChange(_ handler: @escaping (CodeEditorCursorInfo) -> Void) -> SyntaxHighlightedCodeEditor {
        var copy = self
        copy.onCursorChange = handler
        return copy
    }

    public func render() {
        let currentValue = text.value
        let padY = ImGui.GetStyle().pointee.FramePadding.y

        // Keep exact FramePadding + transparent ImGuiCol_Text so ImGui draws frame, selection,
        // blinking cursor, focus ring, and scrollbars natively without monochrome text ghosting.
        ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_FramePadding.rawValue), ImVec2(6.0, padY))
        ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0, 0, 0, 0))

        let safeSize = max(1, bufferSize)
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: safeSize)
        defer {
            buffer.deallocate()
        }
        buffer.initialize(repeating: 0, count: safeSize)

        let utf8 = currentValue.utf8
        let maxBytes = safeSize - 1
        var copyCount = min(utf8.count, maxBytes)
        if copyCount < utf8.count {
            let prefixBytes = Array(utf8.prefix(copyCount + 1))
            while copyCount > 0 && (prefixBytes[copyCount] & 0xC0) == 0x80 {
                copyCount -= 1
            }
        }
        if copyCount > 0 {
            let bytes = Array(utf8.prefix(copyCount))
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                memcpy(buffer, base, copyCount)
            }
        }
        buffer[copyCount] = 0

        let changed = ImGui.InputTextMultiline(label, buffer, safeSize, size, flags, nil, nil)
        let activeValue: String
        if changed {
            activeValue = String(cString: buffer)
            if activeValue != currentValue {
                text.value = activeValue
                onChange?(activeValue)
            }
        } else {
            activeValue = currentValue
        }

        // Query exact child draw list, scroll offset, and clip rect while FramePadding is still pushed.
        var overlayInfo = CImGui_MultilineOverlayInfo()
        let hasOverlay = CImGui_GetLastInputTextMultilineOverlayInfo(label, &overlayInfo)

        ImGui.PopStyleColor(1)
        ImGui.PopStyleVar(1)

        guard hasOverlay, overlayInfo.valid, let dl = overlayInfo.drawList, let font = ImGui.GetFont() else {
            return
        }

        // Report cursor line/col when actively editing
        if overlayInfo.cursorByteOffset >= 0, let onCursorChange {
            let (ln, col) = CodeEditorLayout.lineAndColumn(forByteOffset: Int(overlayInfo.cursorByteOffset), in: activeValue)
            let hasSel = overlayInfo.selectionStart >= 0 && overlayInfo.selectionEnd >= 0
                && overlayInfo.selectionStart != overlayInfo.selectionEnd
            onCursorChange(CodeEditorCursorInfo(line: ln, column: col, hasSelection: hasSel))
        }

        let spans = highlight(activeValue)
        let utf8Bytes = Array(activeValue.utf8)
        let lines = CodeEditorLayout.lineRanges(in: utf8Bytes)
        let lineH = max(1.0, overlayInfo.lineHeight)

        // Compute visible line range for O(visible_lines) rendering even on large scripts
        let firstVisibleLine = max(0, Int(((overlayInfo.clipMinY - overlayInfo.originY) / lineH).rounded(.down)) - 1)
        let lastVisibleLine = min(lines.count - 1, Int(((overlayInfo.clipMaxY - overlayInfo.originY) / lineH).rounded(.up)) + 1)
        guard firstVisibleLine <= lastVisibleLine else { return }

        CImGui_DrawListPushClipRect(
            dl,
            overlayInfo.clipMinX,
            overlayInfo.clipMinY,
            overlayInfo.clipMaxX,
            overlayInfo.clipMaxY,
            true
        )
        defer { CImGui_DrawListPopClipRect(dl) }

        // Optional subtle Platinum error-line indicator (crisp bottom underline on the offending line)
        if let errLine = errorLine, errLine >= 1, errLine <= lines.count {
            let lineIdx = errLine - 1
            if lineIdx >= firstVisibleLine && lineIdx <= lastVisibleLine {
                let y0 = overlayInfo.originY + Float(lineIdx) * lineH
                let y1 = y0 + lineH
                let errCol = errorHighlightColor ?? (UI.isDarkMode ? 0x384A4AFF : 0x262020CC)
                CImGui_DrawListAddRectFilled(dl, overlayInfo.clipMinX, y0, overlayInfo.clipMaxX, y1, errCol)
                let underlineCol: ImU32 = UI.isDarkMode ? 0xFF6B6BFF : 0xFF2020C0
                CImGui_DrawListAddLine(dl, overlayInfo.clipMinX + 2, y1 - 1, overlayInfo.clipMaxX - 2, y1 - 1, underlineCol, 1.0)
            }
        }

        // Render each visible line's syntax-colored spans using exact line-prefix width measurement
        // so tabs, spaces, and Unicode characters align pixel-for-pixel with ImGui's caret/selection.
        var spanCursor = 0
        utf8Bytes.withUnsafeBufferPointer { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return }
            let charPtr = UnsafeRawPointer(basePtr).assumingMemoryBound(to: CChar.self)

            for lineIdx in firstVisibleLine...lastVisibleLine {
                let lineRange = lines[lineIdx]
                let lineSpans = CodeEditorLayout.spansForLine(
                    lineRange: lineRange,
                    allSpans: spans,
                    startSpanIndex: &spanCursor
                )
                guard !lineSpans.isEmpty else { continue }
                let y = overlayInfo.originY + Float(lineIdx) * lineH
                let lineBasePtr = charPtr.advanced(by: lineRange.lowerBound)

                for span in lineSpans {
                    let prefixLen = span.utf8Range.lowerBound - lineRange.lowerBound
                    let spanLen = span.utf8Range.upperBound - span.utf8Range.lowerBound
                    guard spanLen > 0 else { continue }

                    let xOffset = prefixLen > 0 ? CImGui_CalcTextWidthRange(lineBasePtr, Int32(prefixLen)) : 0.0
                    let drawX = overlayInfo.originX + xOffset
                    let tokenPtr = charPtr.advanced(by: span.utf8Range.lowerBound)

                    CImGui_DrawListAddTextRange(dl, font, lineH, drawX, y, span.color, tokenPtr, Int32(spanLen))
                    if span.isBold {
                        // Subtle 0.6px faux-bold pass preserves identical monospace/proportional advance width
                        CImGui_DrawListAddTextRange(dl, font, lineH, drawX + 0.6, y, span.color, tokenPtr, Int32(spanLen))
                    }
                }
            }
        }
    }
}

/// A reusable declarative read-only multiline text view with syntax highlighting,
/// native text selection (`Cmd+A` / mouse drag / double-click), clipboard copy (`Cmd+C`),
/// Platinum CDEF 24 scrolling, and an optional right-click context menu.
///
/// Backed by ``SyntaxHighlightedCodeEditor`` in `ImGuiInputTextFlags_ReadOnly` mode with a
/// constant binding (never mutating state on idle frames) and automatic buffer sizing so
/// large pretty-printed outputs render without truncation.
public struct HighlightedTextView: UIComponent {
    private let label: String
    private let text: String
    private var size: ImVec2
    private var flags: ImGuiInputTextFlags
    private var highlight: (String) -> [CodeEditorSpan]
    private var contextMenuContent: (() -> Void)?

    /// Creates a read-only syntax-highlighted multiline text view.
    /// - Parameters:
    ///   - label: ImGui widget label/ID (e.g. `"##script_result_view"`).
    ///   - text: Read-only text content to display.
    ///   - size: Widget dimensions (width, height).
    ///   - flags: Additional `ImGuiInputTextFlags` (`ReadOnly` is always enforced).
    ///   - highlight: Closure returning UTF-8 byte spans with packed `ImU32` colors for `text`.
    public init(
        _ label: String,
        text: String,
        size: ImVec2 = ImVec2(0, 0),
        flags: ImGuiInputTextFlags = ImGuiInputTextFlags(ImGuiInputTextFlags_ReadOnly.rawValue),
        highlight: @escaping (String) -> [CodeEditorSpan]
    ) {
        self.label = label
        self.text = text
        self.size = size
        self.flags = flags | ImGuiInputTextFlags(ImGuiInputTextFlags_ReadOnly.rawValue)
        self.highlight = highlight
    }

    /// Attach a right-click context menu (e.g. `Copy Result` / `Copy Event Log`) that works
    /// in both single-window and native multi-window modes, including while text is selected.
    public func contextMenu(@UIBuilder _ content: @escaping () -> Void) -> HighlightedTextView {
        var copy = self
        copy.contextMenuContent = content
        return copy
    }

    public func render() {
        let bufferCapacity = max(4096, text.utf8.count + 64)
        SyntaxHighlightedCodeEditor(
            label,
            text: .constant(text),
            size: size,
            bufferSize: bufferCapacity,
            flags: flags,
            highlight: highlight
        ).render()

        if let menuContent = contextMenuContent {
            let popupKey = "##ctx_htv_\(label)"
            if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                let hovered = ImGui.IsItemHovered(
                    ImGuiHoveredFlags(ImGuiHoveredFlags_AllowWhenBlockedByActiveItem.rawValue)
                )
                if hovered && ImGui.IsMouseReleased(1) {
                    NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImGui.GetMousePos())
                }
                if NativeWindowManager.shared.isPopupOpen(id: popupKey) {
                    NativeWindowManager.shared.enqueueMenuPopup(id: popupKey, content: menuContent)
                }
            } else {
                if ImGui.BeginPopupContextItem(popupKey, 1) {
                    menuContent()
                    ImGui.EndPopup()
                }
            }
        }
    }
}

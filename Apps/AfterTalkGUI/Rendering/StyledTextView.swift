// StyledTextView.swift
// AfterTalkGUI
//
// Declarative SwiftImGui renderer for Classic Mac SimpleText / TeachText 'styl' documents.
// Renders per-run font families (Chicago, Geneva, New York/Times, Monaco/Courier),
// point-size scaling, 48-bit RGB colors, bold, italic, underline, outline, and shadow
// with accurate word wrapping and baseline alignment inside a Canvas.

import Foundation
import SwiftImGui
import CImGui
import Utilities

@MainActor
struct StyledTextView: Screen {
    let document: DecodedMacStyledText
    let availableWidth: Float

    private struct PositionedPiece {
        let text: String
        let font: UnsafeMutablePointer<ImFont>
        let fontSize: Float
        let x: Float
        let width: Float
        let height: Float
        let style: MacStyleRecord
    }

    private struct LayoutLine {
        var pieces: [PositionedPiece] = []
        var lineHeight: Float = 16
        var y: Float = 0
    }

    @UIBuilder var body: Void {
        let layoutWidth = max(120, availableWidth - 16)
        let (lines, totalHeight) = computeLayout(maxWidth: layoutWidth)
        let canvasHeight = max(24, totalHeight + 12)

        let dark = UI.isDarkMode
        let outlineInteriorCol = UI.platinumDocumentBgU32
        Canvas(width: layoutWidth, height: canvasHeight) { dl, rect in
            let originX = rect.minX + 6
            let originY = rect.minY + 6

            for line in lines {
                let baselineBottom = originY + line.y + line.lineHeight
                for piece in line.pieces {
                    // Align pieces of mixed point sizes cleanly along a shared baseline
                    let drawY = baselineBottom - piece.height
                    let drawX = originX + piece.x
                    let rawR = piece.style.color.r
                    let rawG = piece.style.color.g
                    let rawB = piece.style.color.b
                    let fg: ImU32
                    if dark {
                        if rawR < 40 && rawG < 40 && rawB < 40 {
                            // Classic Mac 'styl' default black ink -> light ink on Dark Platinum paper
                            fg = IM_COL32(0xEC, 0xEC, 0xF2, 255)
                        } else {
                            // Lift dark chromatic/gray inks designed for white paper so they stay legible on #1B1B1F
                            let luma = 0.299 * Float(rawR) + 0.587 * Float(rawG) + 0.114 * Float(rawB)
                            if luma < 125.0 {
                                let t = min(0.68, (125.0 - luma) / 155.0)
                                let r = UInt8(min(255, Int((Float(rawR) + (242.0 - Float(rawR)) * t).rounded())))
                                let g = UInt8(min(255, Int((Float(rawG) + (242.0 - Float(rawG)) * t).rounded())))
                                let b = UInt8(min(255, Int((Float(rawB) + (248.0 - Float(rawB)) * t).rounded())))
                                fg = IM_COL32(r, g, b, 255)
                            } else {
                                fg = IM_COL32(rawR, rawG, rawB, 255)
                            }
                        }
                    } else {
                        fg = IM_COL32(rawR, rawG, rawB, 255)
                    }
                    let face = piece.style.face

                    if face.contains(.shadow) {
                        let shadowCol = dark
                            ? IM_COL32(0x00, 0x00, 0x00, 210)
                            : IM_COL32(0x88, 0x88, 0x88, 210)
                        dl.pointee.AddText(
                            piece.font, piece.fontSize,
                            ImVec2(drawX + 1.5, drawY + 1.5),
                            shadowCol, piece.text, nil, 0, nil
                        )
                    }

                    if face.contains(.outline) {
                        let offsets: [(Float, Float)] = [(-1, 0), (1, 0), (0, -1), (0, 1)]
                        for (ox, oy) in offsets {
                            dl.pointee.AddText(
                                piece.font, piece.fontSize,
                                ImVec2(drawX + ox, drawY + oy),
                                fg, piece.text, nil, 0, nil
                            )
                        }
                        dl.pointee.AddText(
                            piece.font, piece.fontSize,
                            ImVec2(drawX, drawY),
                            outlineInteriorCol, piece.text, nil, 0, nil
                        )
                    } else {
                        dl.pointee.AddText(
                            piece.font, piece.fontSize,
                            ImVec2(drawX, drawY),
                            fg, piece.text, nil, 0, nil
                        )
                        // Faux-bold pass when the active font isn't already heavy Charcoal
                        if face.contains(.bold) && piece.font != AppFonts.charcoal {
                            dl.pointee.AddText(
                                piece.font, piece.fontSize,
                                ImVec2(drawX + 0.85, drawY),
                                fg, piece.text, nil, 0, nil
                            )
                        }
                    }

                    if face.contains(.underline) && !piece.text.allSatisfy({ $0 == " " }) {
                        let ulY = drawY + piece.height - 1.0
                        dl.pointee.AddLine(
                            ImVec2(drawX, ulY),
                            ImVec2(drawX + piece.width, ulY),
                            fg,
                            face.contains(.bold) ? 1.5 : 1.0
                        )
                    }
                }
            }
        }
    }

    private func resolveFont(for style: MacStyleRecord) -> (font: UnsafeMutablePointer<ImFont>?, baseSize: Float) {
        if style.face.contains(.italic) {
            if style.fontCategory == .serif, let serifItalic = AppFonts.serifItalic {
                return (serifItalic, 16.0)
            }
            if let italic = AppFonts.italic {
                return (italic, 16.0)
            }
        }
        switch style.fontCategory {
        case .system:
            return (AppFonts.charcoal ?? AppFonts.genevaMedium ?? UI.currentFont, 16.0)
        case .monospace:
            return (AppFonts.monospace ?? AppFonts.geneva ?? UI.currentFont, 12.0)
        case .serif:
            return (AppFonts.serif ?? AppFonts.genevaMedium ?? AppFonts.geneva ?? UI.currentFont, 16.0)
        case .sansSerif, .symbol:
            if style.face.contains(.bold), let charcoal = AppFonts.charcoal {
                return (charcoal, 16.0)
            }
            return (AppFonts.genevaMedium ?? AppFonts.geneva ?? UI.currentFont, 15.0)
        }
    }

    private func scaledPointSize(for style: MacStyleRecord) -> Float {
        // Classic Mac 9-36pt mapped smoothly to logical UI points (12pt -> ~14px readable)
        let raw = max(9, min(36, Int(style.fontSize)))
        return max(11.0, min(34.0, Float(raw) * 1.15))
    }

    private func measureWidth(_ text: String, font: UnsafeMutablePointer<ImFont>, fontSize: Float, baseSize: Float) -> Float {
        let measured = UI.calcTextSize(text, font: font).x
        guard baseSize > 0 else { return measured }
        return measured * (fontSize / baseSize)
    }

    private func computeLayout(maxWidth: Float) -> ([LayoutLine], Float) {
        let usableWidth = max(80, maxWidth - 12)
        var lines: [LayoutLine] = []
        var currentLine = LayoutLine(pieces: [], lineHeight: 16, y: 0)
        var penX: Float = 0

        func flushLine(minHeight: Float = 16) {
            currentLine.lineHeight = max(currentLine.lineHeight, minHeight)
            lines.append(currentLine)
            currentLine = LayoutLine(pieces: [], lineHeight: 16, y: 0)
            penX = 0
        }

        for run in document.runs {
            let (maybeFont, baseSize) = resolveFont(for: run.style)
            guard let font = maybeFont else { continue }
            let fontSize = scaledPointSize(for: run.style)
            let lineH = max(fontSize * 1.25, 16.0)

            // Split run by explicit newlines first
            let paragraphs = run.text.split(separator: "\n", omittingEmptySubsequences: false)
            for (pIdx, para) in paragraphs.enumerated() {
                if pIdx > 0 {
                    flushLine(minHeight: lineH)
                }
                guard !para.isEmpty else { continue }

                // Tokenize preserving whitespace so wrapping is clean and faithful
                let tokens = tokenizeWords(String(para))
                for token in tokens {
                    let expanded = token.replacingOccurrences(of: "\t", with: "    ")
                    let w = measureWidth(expanded, font: font, fontSize: fontSize, baseSize: baseSize)
                    let isWhitespace = expanded.allSatisfy { $0 == " " }

                    if penX > 0 && !isWhitespace && penX + w > usableWidth {
                        flushLine(minHeight: lineH)
                    }
                    if penX == 0 && isWhitespace && currentLine.pieces.isEmpty {
                        // Still allow explicit leading indentation on a fresh paragraph
                    }

                    currentLine.pieces.append(PositionedPiece(
                        text: expanded,
                        font: font,
                        fontSize: fontSize,
                        x: penX,
                        width: w,
                        height: fontSize,
                        style: run.style
                    ))
                    currentLine.lineHeight = max(currentLine.lineHeight, lineH)
                    penX += w
                }
            }
        }

        if !currentLine.pieces.isEmpty || lines.isEmpty {
            lines.append(currentLine)
        }

        var y: Float = 0
        for i in 0..<lines.count {
            lines[i].y = y
            y += lines[i].lineHeight + 2
        }
        return (lines, y)
    }

    private func tokenizeWords(_ str: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSpace = false
        for ch in str {
            let isSp = (ch == " " || ch == "\t")
            if !current.isEmpty && isSp != inSpace {
                result.append(current)
                current = ""
            }
            current.append(ch)
            inSpace = isSp
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}

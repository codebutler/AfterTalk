// TextFit.swift
// AfterTalkGUI
//
// The one way to shorten text that doesn't fit: end it with "…".

import Foundation
import SwiftImGui
import CImGui

/// Shortens text that does not fit.
enum TextFit {
    /// Shortens `text` to one line of at most `maxWidth`.
    @MainActor
    static func line(_ text: String, font: UnsafeMutablePointer<ImFont>?, maxWidth: Float) -> String {
        longestPrefix(of: text) { UI.calcTextSize($0, font: font).x <= maxWidth }
    }

    /// Joins the lines of `text` and shortens the result to at most `maxLines` wrapped lines.
    @MainActor
    static func paragraph(
        _ text: String,
        font: UnsafeMutablePointer<ImFont>?,
        wrapWidth: Float,
        maxLines: Int
    ) -> (text: String, isShortened: Bool) {
        let joined = text
            .split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let lineHeight = max(12, UI.calcTextSize("Ag", font: font).y)
        let maxHeight = lineHeight * Float(maxLines) + 4
        let fitted = longestPrefix(of: joined) {
            UI.calcTextSize($0, font: font, wrapWidth: wrapWidth).y <= maxHeight
        }
        return (fitted, fitted != joined)
    }

    /// `text` if it fits, or else as much of it as fits together with "…". Keeps at least one character.
    static func longestPrefix(of text: String, fits: (String) -> Bool) -> String {
        guard !text.isEmpty, !fits(text) else { return text }
        let characters = Array(text)
        func shortened(_ count: Int) -> String {
            String(characters[..<count]).trimmingCharacters(in: .whitespaces) + "…"
        }
        var low = 1
        var high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(shortened(middle)) { low = middle } else { high = middle - 1 }
        }
        return shortened(low)
    }
}

// AppFonts.swift
// AfterTalkGUI
//
// Loads and stores application fonts from bundled TTF resources and system monospace fallback.

import Foundation
import CImGui
import SwiftImGui

@MainActor
enum AppFonts {
    /// Charcoal — main UI font (Classic Mac OS Platinum system font).
    private(set) static var charcoal: UnsafeMutablePointer<ImFont>?

    /// Charcoal 15px — crisp toolbar Control-Strip button font balanced with 16x16 icons.
    private(set) static var charcoalToolbar: UnsafeMutablePointer<ImFont>?

    /// Charcoal 13px — bold small system font for Get Info labels (matches Geneva 13px values).
    private(set) static var charcoalSmall: UnsafeMutablePointer<ImFont>?

    /// Geneva 12px — small system font for icon labels, captions, and metadata grids.
    private(set) static var geneva: UnsafeMutablePointer<ImFont>?

    /// Geneva 13px — list and table font (Finder list view, Control Panel tables).
    private(set) static var genevaList: UnsafeMutablePointer<ImFont>?

    /// Geneva 15px — larger readable Geneva for Chooser icon labels.
    private(set) static var genevaMedium: UnsafeMutablePointer<ImFont>?

    /// Fixed-width monospace font (Monaco / Menlo) for hex dumps, logs, and text viewers.
    private(set) static var monospace: UnsafeMutablePointer<ImFont>?

    /// Classic serif font (New York / Times / Georgia / DejaVu Serif) for SimpleText styled documents.
    private(set) static var serif: UnsafeMutablePointer<ImFont>?

    /// Italic sans-serif font for SimpleText italic runs.
    private(set) static var italic: UnsafeMutablePointer<ImFont>?

    /// Italic serif font for SimpleText Times/New York italic runs.
    private(set) static var serifItalic: UnsafeMutablePointer<ImFont>?

    /// Load fonts from the app's resource bundle. Call from Application's
    /// onConfigure closure so the ImGui context is ready.
    static func load(dpiScale: Float) {
        // Charcoal 16px (system font), 15px (compact Control-Strip toolbar), & 13px (small labels)
        charcoal = PlatformBridge.loadBundledFont(named: "Charcoal", ext: "ttf", pixelSize: 16.0 * dpiScale)
        charcoalToolbar = PlatformBridge.loadBundledFont(named: "Charcoal", ext: "ttf", pixelSize: 15.0 * dpiScale)
        charcoalSmall = PlatformBridge.loadBundledFont(named: "Charcoal", ext: "ttf", pixelSize: 13.0 * dpiScale)
        Tooltip.font = charcoalSmall

        // Geneva 12px (captions/icon labels), 13px (tables), & 15px (Chooser icon captions) — rasterized at native DPI.
        geneva = PlatformBridge.loadBundledFont(named: "Geneva", ext: "ttf", pixelSize: 12.0 * dpiScale)
        genevaList = PlatformBridge.loadBundledFont(named: "Geneva", ext: "ttf", pixelSize: 13.0 * dpiScale)
        genevaMedium = PlatformBridge.loadBundledFont(named: "Geneva", ext: "ttf", pixelSize: 15.0 * dpiScale)

        // Classic Mac Monaco / Menlo / SF Mono (macOS), DejaVu/Liberation Mono (Linux), or built-in vector mono (WASI)
        monospace = PlatformBridge.loadSystemMonospaceFont(pixelSize: 12.0 * dpiScale)

        // Serif font for SimpleText Times / New York / Palatino runs
        serif = PlatformBridge.loadOptionalFont(fromPaths: [
            "/System/Library/Fonts/Supplemental/Times New Roman.ttf",
            "/System/Library/Fonts/Supplemental/Georgia.ttf",
            "/System/Library/Fonts/NewYork.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif.ttf",
        ], pixelSize: 16.0 * dpiScale)

        // Sans-serif italic for SimpleText italic runs
        italic = PlatformBridge.loadOptionalFont(fromPaths: [
            "/System/Library/Fonts/Supplemental/Arial Italic.ttf",
            "/System/Library/Fonts/Supplemental/Verdana Italic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Italic.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Oblique.ttf",
        ], pixelSize: 16.0 * dpiScale)

        // Serif italic for SimpleText Times / New York italic runs
        serifItalic = PlatformBridge.loadOptionalFont(fromPaths: [
            "/System/Library/Fonts/Supplemental/Times New Roman Italic.ttf",
            "/System/Library/Fonts/Supplemental/Georgia Italic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Italic.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Italic.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif-Italic.ttf",
        ], pixelSize: 16.0 * dpiScale)

        EmojiPictures.add(to: [
            charcoal, charcoalToolbar, charcoalSmall, geneva, genevaList, genevaMedium,
            monospace, serif, italic, serifItalic,
        ])
    }
}

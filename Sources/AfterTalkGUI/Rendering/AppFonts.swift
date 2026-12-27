// AppFonts.swift
// AfterTalkGUI
//
// Loads and stores application fonts from bundled TTF resources and system monospace fallback.

import Foundation
import CImGui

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
        #if os(WASI)
        // Load bundled Classic Mac OS Platinum TTF fonts from browser-registered memory buffers.
        if let charcoalData = WASIAssetRegistry.assets["Fonts/Charcoal.ttf"] {
            charcoalData.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                let len = Int32(buf.count)
                charcoal = CImGui_LoadFontFromMemory(base, len, 16.0 * dpiScale)
                charcoalToolbar = CImGui_LoadFontFromMemory(base, len, 15.0 * dpiScale)
                charcoalSmall = CImGui_LoadFontFromMemory(base, len, 13.0 * dpiScale)
            }
        }
        if let genevaData = WASIAssetRegistry.assets["Fonts/Geneva.ttf"] {
            genevaData.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                let len = Int32(buf.count)
                geneva = CImGui_LoadFontFromMemory(base, len, 12.0 * dpiScale)
                genevaList = CImGui_LoadFontFromMemory(base, len, 13.0 * dpiScale)
                genevaMedium = CImGui_LoadFontFromMemory(base, len, 15.0 * dpiScale)
            }
        }
        if let monoData = WASIAssetRegistry.assets["Fonts/Monaco.ttf"] {
            monoData.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                monospace = CImGui_LoadFontFromMemory(base, Int32(buf.count), 12.0 * dpiScale)
            }
        } else {
            // Crisp built-in ProggyVector monospace fallback for hex dumps, logs, and AppleScript.
            CImGui_LoadDefaultVectorFont(13.0 * dpiScale)
            if let atlas = CImGui_GetCurrentFontAtlas(), CImGui_GetFontCount() > 0 {
                monospace = atlas.pointee.Fonts[CImGui_GetFontCount() - 1]
            }
        }
        #else
        // Charcoal 16px (system font), 15px (compact Control-Strip toolbar), & 13px (small labels)
        if let url = AppResources.bundle.url(forResource: "Charcoal", withExtension: "ttf", subdirectory: "Fonts") {
            charcoal = CImGui_LoadFontFromFile(url.path, 16.0 * dpiScale)
            charcoalToolbar = CImGui_LoadFontFromFile(url.path, 15.0 * dpiScale)
            charcoalSmall = CImGui_LoadFontFromFile(url.path, 13.0 * dpiScale)
        }
        // Geneva 12px (captions/icon labels), 13px (tables), & 15px (Chooser icon captions) — rasterized at native DPI.
        if let url = AppResources.bundle.url(forResource: "Geneva", withExtension: "ttf", subdirectory: "Fonts") {
            geneva = CImGui_LoadFontFromFile(url.path, 12.0 * dpiScale)
            genevaList = CImGui_LoadFontFromFile(url.path, 13.0 * dpiScale)
            genevaMedium = CImGui_LoadFontFromFile(url.path, 15.0 * dpiScale)
        }
        // Classic Mac Monaco / Menlo / SF Mono (macOS) or DejaVu/Liberation Mono (Linux)
        let monoCandidates = [
            "/System/Library/Fonts/Monaco.ttf",
            "/System/Library/Fonts/Menlo.ttc",
            "/System/Library/Fonts/SFNSMono.ttf",
            "/System/Library/Fonts/Courier.ttc",
            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
        ]
        for path in monoCandidates where FileManager.default.fileExists(atPath: path) {
            if let loaded = CImGui_LoadFontFromFile(path, 12.0 * dpiScale) {
                monospace = loaded
                // Classic Monaco.ttf omits several Unicode arrows (e.g. U+2190 '←') and symbols;
                // merge Menlo.ttc as a fallback so Monaco renders all Classic glyphs while missing
                // Unicode arrows/operators fall back cleanly instead of showing '?'.
                if path == "/System/Library/Fonts/Monaco.ttf"
                    && FileManager.default.fileExists(atPath: "/System/Library/Fonts/Menlo.ttc") {
                    _ = CImGui_MergeFontFromFile("/System/Library/Fonts/Menlo.ttc", 12.0 * dpiScale)
                }
                break
            }
        }
        // Serif font for SimpleText Times / New York / Palatino runs
        let serifCandidates = [
            "/System/Library/Fonts/Supplemental/Times New Roman.ttf",
            "/System/Library/Fonts/Supplemental/Georgia.ttf",
            "/System/Library/Fonts/NewYork.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif.ttf",
        ]
        for path in serifCandidates where FileManager.default.fileExists(atPath: path) {
            if let loaded = CImGui_LoadFontFromFile(path, 16.0 * dpiScale) {
                serif = loaded
                break
            }
        }
        // Sans-serif italic for SimpleText italic runs
        let italicCandidates = [
            "/System/Library/Fonts/Supplemental/Arial Italic.ttf",
            "/System/Library/Fonts/Supplemental/Verdana Italic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Oblique.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSans-Italic.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Oblique.ttf",
        ]
        for path in italicCandidates where FileManager.default.fileExists(atPath: path) {
            if let loaded = CImGui_LoadFontFromFile(path, 16.0 * dpiScale) {
                italic = loaded
                break
            }
        }
        // Serif italic for SimpleText Times / New York italic runs
        let serifItalicCandidates = [
            "/System/Library/Fonts/Supplemental/Times New Roman Italic.ttf",
            "/System/Library/Fonts/Supplemental/Georgia Italic.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Italic.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Italic.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif-Italic.ttf",
        ]
        for path in serifItalicCandidates where FileManager.default.fileExists(atPath: path) {
            if let loaded = CImGui_LoadFontFromFile(path, 16.0 * dpiScale) {
                serifItalic = loaded
                break
            }
        }
        #endif
    }
}

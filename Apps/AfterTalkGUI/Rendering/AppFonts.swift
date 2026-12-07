// AppFonts.swift
// AfterTalkGUI
//
// Loads and stores application fonts from bundled TTF resources.

import Foundation
import CImGui

@MainActor
enum AppFonts {
    /// Charcoal — main UI font (Classic Mac OS Platinum system font).
    private(set) static var charcoal: UnsafeMutablePointer<ImFont>?

    /// Geneva — lighter weight font for icon labels.
    private(set) static var geneva: UnsafeMutablePointer<ImFont>?

    /// Load fonts from the app's resource bundle. Call from Application's
    /// onConfigure closure so the ImGui context is ready.
    static func load(dpiScale: Float) {
        // Charcoal 16px — Classic Mac OS Platinum system font.
        if let url = AppResources.bundle.url(forResource: "Charcoal", withExtension: "ttf", subdirectory: "Fonts") {
            charcoal = CImGui_LoadFontFromFile(url.path, 16.0 * dpiScale)
        }
        // Geneva 12px for icon labels — rasterized at native size for sharp glyphs.
        if let url = AppResources.bundle.url(forResource: "Geneva", withExtension: "ttf", subdirectory: "Fonts") {
            geneva = CImGui_LoadFontFromFile(url.path, 12.0 * dpiScale)
        }
    }
}

// AppearanceSettings.swift
// AfterTalkGUI
//
// Platinum color scheme and light/dark mode: the user's choice, the host system's, and applying
// the result to the interface.

import Foundation
import SwiftImGui
import AfterTalkClient

/// The user's color scheme and light/dark choice, saved in `UserDefaults`.
@MainActor
final class AppearanceSettings {
    private static let schemeDefaultsKey = "AfterTalkGUI.PlatinumSchemeIndex"
    private static let useSystemSchemeDefaultsKey = "AfterTalkGUI.UseSystemAccentScheme"
    private static let modeDefaultsKey = "AfterTalkGUI.AppearanceMode"

    /// Index into `platinumSchemes`, used when `usesSystemAccent` is off. The default is Lavender.
    @State var schemeIndex: Int = 10
    @State var usesSystemAccent: Bool = true
    /// Scheme made from the host system's accent color (Omarchy on Linux, `NSColor.controlAccentColor` on macOS).
    private(set) var systemAccentScheme: PlatinumScheme = PlatinumScheme.fromSystemAccent(rgb: (0x00, 0x7A, 0xFF))
    @State var omarchyThemeAccent: OmarchyThemeAccent? = nil
    /// Raw `AppearanceMode`.
    @State var mode: Int32 = AppearanceMode.system.rawValue
    /// Set by the command line or environment (`AFTERTALK_APPEARANCE=dark`, `--dark`). Wins over `mode`.
    var modeOverride: AppearanceMode?
    private var observerToken: AnyObject?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.defaults = defaults
        if let stored = defaults.object(forKey: Self.schemeDefaultsKey) as? Int,
           stored >= 0, stored < platinumSchemes.count {
            schemeIndex = stored
        }
        #if os(Linux)
        omarchyThemeAccent = OmarchyThemeParser.loadCurrentLinuxAccent()
        #endif
        if defaults.object(forKey: Self.useSystemSchemeDefaultsKey) != nil {
            usesSystemAccent = defaults.bool(forKey: Self.useSystemSchemeDefaultsKey)
        }
        if environment["AFTERTALK_SCHEME"]?.lowercased() == "system" {
            usesSystemAccent = true
        }
        systemAccentScheme = resolveSystemAccentScheme()
        if let stored = defaults.object(forKey: Self.modeDefaultsKey) as? Int,
           let storedMode = AppearanceMode(rawValue: Int32(stored)) {
            mode = storedMode.rawValue
        }
        switch environment["AFTERTALK_APPEARANCE"]?.lowercased() {
        case "dark": modeOverride = .dark
        case "light": modeOverride = .light
        default: break
        }
    }

    var currentMode: AppearanceMode {
        AppearanceMode(rawValue: mode) ?? .system
    }

    var effectiveMode: AppearanceMode {
        modeOverride ?? currentMode
    }

    var activeScheme: PlatinumScheme {
        if usesSystemAccent {
            return systemAccentScheme
        }
        guard schemeIndex >= 0, schemeIndex < platinumSchemes.count else {
            return platinumSchemes[0]
        }
        return platinumSchemes[schemeIndex]
    }

    private func resolveSystemAccentScheme() -> PlatinumScheme {
        if let accent = omarchyThemeAccent {
            return PlatinumScheme(name: "System", ramp: accent.platinumRamp)
        }
        return PlatinumScheme.fromSystemAccent(rgb: PlatformBridge.systemAccentRGB())
    }

    func selectScheme(_ index: Int, persist: Bool = true) {
        guard index >= 0, index < platinumSchemes.count else { return }
        usesSystemAccent = false
        schemeIndex = index
        platinumSchemes[index].apply()
        if persist {
            defaults.set(false, forKey: Self.useSystemSchemeDefaultsKey)
            defaults.set(index, forKey: Self.schemeDefaultsKey)
        }
    }

    func selectSystemAccentScheme(persist: Bool = true) {
        usesSystemAccent = true
        systemAccentScheme = resolveSystemAccentScheme()
        systemAccentScheme.apply()
        if persist {
            defaults.set(true, forKey: Self.useSystemSchemeDefaultsKey)
        }
    }

    func refreshOmarchyThemeAccent(applyIfMatched: Bool = true) {
        #if os(Linux)
        omarchyThemeAccent = OmarchyThemeParser.loadCurrentLinuxAccent()
        #endif
        systemAccentScheme = resolveSystemAccentScheme()
        if applyIfMatched && usesSystemAccent {
            systemAccentScheme.apply()
        }
    }

    func applyScheme() {
        systemAccentScheme = resolveSystemAccentScheme()
        if usesSystemAccent {
            systemAccentScheme.apply()
            return
        }
        guard schemeIndex >= 0, schemeIndex < platinumSchemes.count else { return }
        platinumSchemes[schemeIndex].apply()
    }

    func selectMode(_ newMode: AppearanceMode, persist: Bool = true) {
        modeOverride = nil
        mode = newMode.rawValue
        if persist {
            defaults.set(Int(newMode.rawValue), forKey: Self.modeDefaultsKey)
        }
        applyMode()
    }

    func applyMode() {
        PlatformBridge.applyNativeAppearance(effectiveMode)
        let isDark: Bool
        switch effectiveMode {
        case .system:
            isDark = PlatformBridge.systemPrefersDarkMode()
        case .light:
            isDark = false
        case .dark:
            isDark = true
        }
        PlatinumSetDarkMode(isDark)
    }

    /// Follow the host system's accent color and light/dark mode while the app runs.
    func observeSystemAppearance() {
        guard observerToken == nil else { return }
        observerToken = PlatformBridge.observeSystemAppearanceChanges { [weak self] in
            guard let self else { return }
            self.systemAccentScheme = self.resolveSystemAccentScheme()
            if self.usesSystemAccent {
                self.systemAccentScheme.apply()
            }
            if self.effectiveMode == .system {
                self.applyMode()
            }
        }
    }
}

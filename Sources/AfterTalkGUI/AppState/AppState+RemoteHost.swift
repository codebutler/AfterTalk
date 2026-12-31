// AppState+RemoteHost.swift
// AfterTalkGUI
//
// What the rest of the app shows for the active host: window titles, which services appear, and
// `aftertalk://admin/...` links. The connection itself is in `RemoteHostController`.

import Foundation
import SwiftImGui
import AfterTalkDaemon

extension AppState {
    /// Formats a Classic Mac window title with the active remote host suffix
    /// when attached to a remote daemon (e.g., `"AfterTalk — Studio Pi"`,
    /// `"Settings — Studio Pi"`), and leaves it unchanged in local mode.
    ///
    /// Always preserves the stable `###windowID` suffix so ImGui never resets
    /// window geometry when switching between local and remote hosts.
    func windowTitle(_ baseTitle: String, windowID: String) -> String {
        switch remoteHost.sessionMode {
        case .local:
            return "\(baseTitle)\(windowID)"
        case .remote(let session):
            return "\(baseTitle) \u{2014} \(session.hostName)\(windowID)"
        }
    }

    /// Runtime capability gates enabling NetBoot, MCP, AirPrint, and FUSE UIs
    /// dynamically in Browser Admin (`AfterTalkGUI.wasm`) when connected to a
    /// remote daemon host that supports them.
    var canShowNetBootUI: Bool { remoteHost.capabilities.supportsNetBoot }
    var canShowMCPUI: Bool { remoteHost.capabilities.supportsMCPTunnel }
    var canShowFUSEUI: Bool { remoteHost.capabilities.supportsFUSE }
    var canShowFSKitUI: Bool { remoteHost.capabilities.supportsFSKit }
    var canShowAirPrintUI: Bool { remoteHost.capabilities.supportsAirPrint }

    /// Opens `Settings -> Remote Management`.
    func openRemoteManagementSettingsWindow() {
        selectedSettingsTab = SettingsPane.remoteManagement.rawValue
        showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
    }

    /// Handles an incoming `aftertalk://admin/...` deep-link invite URL (from macOS
    /// LaunchServices or browser `#key=...` hash navigation), pre-filling the 3-line
    /// pairing box and bringing the pairing UI to the front.
    @discardableResult
    func handleIncomingURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        let lower = raw.lowercased()
        guard lower.hasPrefix("aftertalk://admin/") else { return false }
        remoteHost.keyDraft = raw
        remoteHost.errorMessage = ""
        if showSetupWizard {
            setupWizard.setupMode = .remote
            setupWizard.currentStep = .remoteHost
            SetWindowFocus.now(AfterTalkWindowID.setupWizard)
        } else if PlatformBridge.isBrowserHosted && !showMainWindow {
            remoteHost.showSwitcher = true
            SetWindowFocus.now(AfterTalkWindowID.hostSwitcher)
        } else {
            remoteHost.showAddHost = true
            SetWindowFocus.now(AfterTalkWindowID.addRemoteHost)
        }
        return true
    }
}

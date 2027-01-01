// main.swift
// AfterTalkGUI
//
// AfterTalk GUI - Classic Mac OS 9 Chooser, Finder & Control Panels experience
// Built with SwiftImGui (Dear ImGui + Metal + Mac OS 9 Platinum CDEF/WDEF)

import Foundation
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore
import AppleTalkP2P
import ClassicMacArchives
import CrashReporting
#if os(macOS)
import AppKit
#endif

// MARK: - Widget Gallery CLI

@MainActor
private func parseWidgetGalleryArgs(into appState: AppState) {
    let args = CommandLine.arguments
    if args.contains("--dark") {
        appState.appearance.modeOverride = .dark
    } else if args.contains("--light") {
        appState.appearance.modeOverride = .light
    }
    if args.contains("--setup-wizard") {
        appState.showSetupWizard = true
    }
    guard args.contains("--widget-gallery") else { return }

    appState.showWidgetGallery = true
    appState.showMainWindow = false
    if ProcessInfo.processInfo.environment["AFTERTALK_SCHEME"]?.isEmpty != false {
        appState.appearance.usesSystemAccent = false
        appState.appearance.schemeIndex = 0
    }

    if let outArg = args.first(where: { $0.hasPrefix("--widget-gallery-out=") }) {
        appState.widgetGalleryCapturePath = String(outArg.dropFirst("--widget-gallery-out=".count))
    } else if let idx = args.firstIndex(of: "--widget-gallery-out"),
              args.index(after: idx) < args.endIndex {
        appState.widgetGalleryCapturePath = args[args.index(after: idx)]
    }

    if args.contains("--widget-gallery-exit") {
        appState.widgetGalleryShouldExit = true
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    // Initialize privacy-preserving crash reporting as early as possible
    // (complete no-op when unconfigured, in DEBUG/CI/screenshot runs, or opted out).
    CrashReportingService.shared.startIfAllowed(config: .forComponent(
        .gui, appVersion: AfterTalkVersionResolver.resolve(probe: .current()).versionString
    ))

    let appState = AppState(isInteractiveMockMode: ScreenshotCapture.isInteractiveMockMode)
    appState.refreshInterfaces()
    AppleTalkInterfaceTrafficRegistry.shared.setPacketObserver {
        Application.requestRedraw()
    }
    parseWidgetGalleryArgs(into: appState)
    let statusBar = StatusBarController(appState: appState)
    let scene = AfterTalkScene(state: appState)

    // Wire OS Finder / Linux file manager drag-and-drop:
    // 1. If dropped directly onto a droppable Network Map node, route to that node (print, upload, copy, open, share).
    // 2. When Settings -> AppleShare (File Sharing) is open and focused (or no browser is focused),
    //    dropping a folder or classic disk image (.dsk/.img/.iso/.toast/.hda/.smi) adds it as a shared volume.
    // 3. Otherwise upload into the browser window under the drop (or focused AFP browser window)
    //    or open dropped HFS disk images directly in Platinum Finder.
    let handleFallbackDroppedURLs: ([URL], String?) -> Void = { urls, dropWindowKey in
        guard !urls.isEmpty else { return }
        let isFileSharingSettingsOpen = appState.showSettings
            && appState.selectedSettingsTab == SettingsPane.appleShare.rawValue
        let settingsFocused: Bool = {
            if dropWindowKey == AfterTalkWindowID.settings { return true }
            if case .settings = appState._focusedWindow { return true }
            return false
        }()
        if isFileSharingSettingsOpen && (settingsFocused || appState.focusedSession == nil) {
            var handledAny = false
            for url in urls {
                if appState.fileSharingService.addDroppedURL(url) {
                    handledAny = true
                }
            }
            if handledAny { return }
        }
        if let session = appState.uploadTarget(forDropOnWindow: dropWindowKey) {
            session.uploadURLs(urls, autoDecodeArchives: appState.autoDecodeArchivesOnUpload)
            return
        }
        for url in urls {
            if ClassicMacArchiveFormat.detect(filename: url.lastPathComponent) == .diskImage {
                appState.openLocalDiskImage(url: url)
            }
        }
    }

    Application.onDropFiles = { event in
        if appState.handleExternalFileDropOnNetworkMap(
            urls: event.urls,
            windowKey: event.windowKey,
            position: event.position
        ) {
            return
        }
        handleFallbackDroppedURLs(event.urls, event.windowKey)
    }

    Application.onDropFile = { url in
        handleFallbackDroppedURLs([url], nil)
    }

    // Reopen AfterTalk main window when the Dock icon is clicked and no windows are visible
    Application.onReopen = { _ in
        if !appState.hasAnyVisibleWindow {
            appState.openMainWindow()
        }
    }

    // Handle `aftertalk://admin/...` deep-link invite URLs from macOS LaunchServices
    Application.onOpenURLs = { urls in
        for url in urls {
            if appState.handleIncomingURL(url) {
                break
            }
        }
    }

    // Confirm quit while files are being transferred or a service is running
    let mayQuit = {
        HeadlessCaptureConfig.isCaptureOrCheckActive()
            || ScreenshotCapture.isInteractiveMockMode
            || appState.confirmQuit()
    }
    Application.onFinishQuitting = { await appState.finishQuitting { statusBar.stop() } }
    #if os(macOS)
    Application.onShouldTerminate = { mayQuit() ? .terminateNow : .terminateCancel }
    #elseif os(Linux)
    Application.onShouldQuit = mayQuit
    Application.menus = [AppMenuBar.applicationMenu(for: appState)] + AppMenuBar.menus(for: appState)
    Application.forwardsControlKeys = { appState.controlsOtherComputer }
    #endif

    #if os(macOS)
    let app = Application()
    app.appName = "AfterTalk"
    app.showsMainWindow = appState.showWidgetGallery
    if appState.showWidgetGallery {
        app.initialWindowSize = NSSize(width: 1280, height: 760)
    }
    app.run(
        scene,
        onConfigure: { [weak appState] dpiScale in
            guard let appState else { return }
            appState.finishLaunching(dpiScale: dpiScale) { statusBar.start() }
        },
        onAbout: {
            appState.openAboutDialog()
        },
        onCheckForUpdates: {
            #if AFTERTALK_MAC_APP_STORE
            return nil
            #else
            guard PlatformBridge.supportsSoftwareUpdates && appState.updateService.showsUpdateUI else { return nil }
            return { appState.checkForUpdates() }
            #endif
        }(),
        onSettings: {
            appState.openSettingsWindow()
        },
        menus: AppMenuBar.menus(for: appState)
    )
    #else
    let app = Application()
    app.appName = "AfterTalk"
    app.showsMainWindow = appState.showWidgetGallery
    if appState.showWidgetGallery {
        app.initialWindowSize = (width: 1280, height: 760)
    }
    app.run(
        scene,
        onConfigure: { [weak appState] dpiScale in
            guard let appState else { return }
            appState.finishLaunching(dpiScale: dpiScale) { statusBar.start() }
        }
    )
    #endif
}

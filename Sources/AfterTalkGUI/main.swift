// main.swift
// AfterTalkGUI
//
// AfterTalk GUI - Classic Mac OS 9 Chooser, Finder & Control Panels experience
// Built with SwiftImGui (Dear ImGui + Metal + Mac OS 9 Platinum CDEF/WDEF)

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import CrashReporting
#if os(macOS)
import AppKit
#endif

// MARK: - Main Scene

@MainActor
struct AfterTalkScene: Scene {
    let state: AppState

    func render() {
        // Load system icon textures on first frame (Metal device is ready by now)
        SystemIconTextures.shared.loadAll()

        state._focusedGetInfo = nil

        // Render Platinum Widget Gallery if launched with --widget-gallery
        if state.showWidgetGallery {
            WidgetGalleryScreen(appState: state).render()
        }

        // Render First-Time Setup Assistant if open
        if state.showSetupWizard {
            SetupWizardScreen(appState: state).render()
        }

        // Render Classic Mac OS 9 Platinum About AfterTalk dialog if open
        if state.showAbout {
            AboutDialog(appState: state).render()
        }

        #if !AFTERTALK_MAC_APP_STORE
        // Render Classic Mac OS 9 Platinum Software Update dialog if open
        if state.showUpdateDialog {
            UpdateDialog(appState: state).render()
        }
        #endif

        // Render Unified Main "AfterTalk" Window (Toolbar Strip + Zoom-collapsible Chooser)
        if state.showMainWindow {
            MainWindowScreen(state: state).render()
            if !state.showMainWindow {
                state.stopDiscovery()
            }
        }
        if state.showCustomizeToolbar {
            CustomizeToolbarDialog(appState: state).render()
        }

        // Render unified Settings window
        if state.showSettings {
            SettingsScreen(appState: state).render()
        }

        // Render live operational & monitoring windows
        if state.showMountedVolumes {
            MountedVolumesScreen(appState: state).render()
        }
        if state.showAppleShareActivity {
            AppleShareActivityScreen(appState: state).render()
        }
        if state.showPrinters {
            PrintingActivityScreen(appState: state).render()
        }
        if state.showAppleTalkTools {
            AppleTalkToolsScreen(appState: state).render()
            if !state.showAppleTalkTools {
                state.pingService.stop()
                state.networkInspector.stopAll()
                state.packetMonitor.stop()
            }
        }
        if state.showRouterActivity {
            RouterActivityScreen(appState: state).render()
        }
        if state.showProgramLinking {
            ProgramLinkingScreen(appState: state).render()
            if !state.showProgramLinking {
                state.ppcService.stop()
            }
        }
        if state.showScriptEditor {
            ScriptEditorScreen(appState: state).render()
            if !state.showScriptEditor {
                state.scriptEditorService.stop()
            }
        }
        if state.showP2PActivity {
            P2PActivityScreen(appState: state).render()
        }
        #if os(macOS)
        if state.showHelperMonitor {
            HelperMonitorScreen(appState: state).render()
            if !state.showHelperMonitor {
                state.helperMonitor.disconnect()
            }
        }
        #endif
        if state.showRetroProxyLog {
            ProxyActivityScreen(appState: state).render()
        }
        if state.showNetBootActivity {
            NetBootActivityScreen(appState: state).render()
        }
        if state.showARAPActivity {
            ARAPActivityScreen(appState: state).render()
        }
        if state.showMCPActivity {
            MCPActivityScreen(appState: state).render()
        }
        if state.showMCPAgentInstructions {
            MCPAgentInstructionsScreen(appState: state).render()
        }
        for remoteWin in state.anaService.remoteWindows {
            if remoteWin.isOpen {
                ANARemoteScreenView(window: remoteWin, appState: state).render()
            }
        }
        let closedRemote = state.anaService.remoteWindows.filter { !$0.isOpen }
        if !closedRemote.isEmpty {
            state.anaService.remoteWindows.removeAll { !$0.isOpen }
            state.anaService.handleClosedRemoteWindows(closedRemote)
        }
        if state.anaService.audioController.isOpen {
            ANAAudioDialog(appState: state).render()
            if !state.anaService.audioController.isOpen {
                state.anaService.audioController.stop()
            }
        }
        for chatWin in state.anaService.chatWindows {
            if chatWin.isOpen {
                ANATextChatView(window: chatWin, appState: state).render()
            }
        }
        let closedChat = state.anaService.chatWindows.filter { !$0.isOpen }
        if !closedChat.isEmpty {
            state.anaService.chatWindows.removeAll { !$0.isOpen }
            state.anaService.handleClosedChatWindows(closedChat)
        }
        for tbWin in state.timbuktuService.remoteWindows {
            if tbWin.isOpen {
                TimbuktuRemoteScreenView(window: tbWin, appState: state).render()
            }
        }
        let closedTB = state.timbuktuService.remoteWindows.filter { !$0.isOpen }
        if !closedTB.isEmpty {
            state.timbuktuService.remoteWindows.removeAll { !$0.isOpen }
            state.timbuktuService.handleClosedRemoteWindows(closedTB)
        }

        // Render Login dialog if connecting to a new server
        if let server = state.loginServer {
            LoginScreen(state: state, server: server).render()
            if state.showChangePasswordModal {
                ChangePasswordDialog(state: state, server: server).render()
            }
        }

        // Render Volume Select window if choosing volumes on an authenticated server
        if let volState = state.volumeSelectState {
            if volState.isOpen {
                VolumeSelectScreen(state: state, volumeState: volState).render()
            }
            if !volState.isOpen {
                state.dismissVolumeSelect()
            }
        }

        // Render all open Finder browser windows (across multiple volumes & servers)
        for session in state.browserSessions {
            if session.isOpen {
                FileBrowserScreen(session: session, appState: state).render()
            }
        }
        let closedSessions = state.browserSessions.filter { !$0.isOpen }
        if !closedSessions.isEmpty {
            state.browserSessions.removeAll { !$0.isOpen }
            state.handleClosedSessions(closedSessions)
        }

        // Render all open read-only HFS Disk Image browser windows
        for diskSession in state.diskImageSessions {
            if diskSession.isOpen {
                DiskImageBrowserScreen(session: diskSession, appState: state).render()
            }
        }
        let closedDiskImages = state.diskImageSessions.filter { !$0.isOpen }
        if !closedDiskImages.isEmpty {
            state.diskImageSessions.removeAll { !$0.isOpen }
            state.handleClosedDiskImages(closedDiskImages)
        }

        // Render all open Get Info windows
        for entry in state.getInfoWindows {
            if entry.isOpen {
                GetInfoDialog(entry: entry, appState: state).render()
            }
        }
        state.getInfoWindows.removeAll { !$0.isOpen }

        // Render all open Connection & Volume Info windows
        for entry in state.connectionInfoWindows {
            if entry.isOpen {
                ConnectionInfoDialog(entry: entry, appState: state).render()
            }
        }
        state.connectionInfoWindows.removeAll { !$0.isOpen }

        // Global dialogs (shown on top of any screen)
        ServerAddressDialog(state: state).render()
        if state.loginServer == nil {
            ConnectingDialog(state: state).render()
        }
        ErrorAlertDialog(state: state).render()
    }
}

// MARK: - Widget Gallery CLI

@MainActor
private func parseWidgetGalleryArgs(into appState: AppState) {
    let args = CommandLine.arguments
    if args.contains("--dark") {
        appState.appearanceOverride = .dark
    } else if args.contains("--light") {
        appState.appearanceOverride = .light
    }
    if args.contains("--setup-wizard") {
        appState.showSetupWizard = true
    }
    guard args.contains("--widget-gallery") else { return }

    appState.showWidgetGallery = true
    appState.showMainWindow = false
    if ProcessInfo.processInfo.environment["AFTERTALK_SCHEME"]?.isEmpty != false {
        appState.useSystemAccentScheme = false
        appState.currentSchemeIndex = 0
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

#if !os(WASI)
MainActor.assumeIsolated {
    // Initialize privacy-preserving crash reporting as early as possible
    // (complete no-op when unconfigured, in DEBUG/CI/screenshot runs, or opted out).
    CrashReportingService.shared.startIfAllowed(config: .forComponent(.gui))

    let appState = AppState()
    appState.refreshInterfaces()
    parseWidgetGalleryArgs(into: appState)
    let statusBar = StatusBarController(appState: appState)
    let scene = AfterTalkScene(state: appState)

    // Wire OS Finder file drag-and-drop -> upload into focused browser window (with optional auto-decode)
    // or open dropped HFS disk images (.dsk/.img/.smi) directly in Platinum Finder.
    Application.onDropFile = { url in
        if let session = appState.focusedSession {
            session.uploadURLs([url], autoDecodeArchives: appState.autoDecodeArchivesOnUpload)
        } else if ClassicMacArchiveFormat.detect(filename: url.lastPathComponent) == .diskImage {
            appState.openLocalDiskImage(url: url)
        }
    }

    // Reopen AfterTalk main window when the Dock icon is clicked and no windows are visible
    Application.onReopen = { _ in
        if !appState.hasAnyVisibleWindow {
            appState.openMainWindow()
        }
    }

    #if os(macOS)
    // Confirm quit when File Sharing or Virtual LaserWriter is actively running
    Application.onShouldTerminate = {
        guard !HeadlessCaptureConfig.isCaptureOrCheckActive(),
              !appState.skipQuitConfirmationForRelaunch,
              appState.hasActiveBackgroundServices else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let runningFile = appState.fileSharingService.isRunning
        let runningPrint = appState.printSharingService.isRunning
        let runningMacIP = appState.macIPGatewayService.isRunning
        let runningTime = appState.timeServerService.isRunning
        let runningProxy = appState.retroProxyService.isAnyRunning
        let runningRouter = appState.routerService.isRunning
        var activeNames: [String] = []
        if runningFile { activeNames.append("AppleShare") }
        if runningPrint { activeNames.append("Virtual LaserWriter") }
        if runningMacIP { activeNames.append("MacIP Gateway") }
        if runningTime { activeNames.append("Network Time Server") }
        if runningProxy { activeNames.append("Retro Proxy") }
        if runningRouter { activeNames.append("AppleTalk Router") }
        let joined = activeNames.joined(separator: ", ")
        alert.messageText = "Stop \(joined) and quit AfterTalk?"
        alert.informativeText = "\(joined) \(activeNames.count == 1 ? "is" : "are") currently running. Quitting AfterTalk will stop active AppleTalk services and disconnect clients."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    // Menu enablement predicates (strictly scoped to focused browser)
    let hasBrowser: () -> Bool = { appState.focusedSession != nil }
    let hasAnyFinderWindow: () -> Bool = {
        appState.focusedSession != nil || appState.focusedDiskImageSession != nil
    }
    let hasSelection: () -> Bool = { !(appState.focusedSession?.selectedItems.isEmpty ?? true) }
    let hasSingleSelection: () -> Bool = { appState.focusedSession?.selectedItems.count == 1 }
    let hasSingleFileSelection: () -> Bool = {
        guard let items = appState.focusedSession?.selectedItems,
              items.count == 1, let first = items.first else { return false }
        return !first.isDirectory
    }
    let hasSingleResourceForkFile: () -> Bool = {
        guard let items = appState.focusedSession?.selectedItems,
              items.count == 1, let first = items.first else { return false }
        return !first.isDirectory && first.resourceForkLength > 0
    }
    let canOpenParent: () -> Bool = { appState.focusedSession?.canOpenEnclosingFolder == true }
    let canPasteFiles: () -> Bool = {
        appState.focusedSession != nil && appState.fileClipboard != nil && !UI.isWantTextInput
    }
    let canCopyFiles: () -> Bool = {
        !(appState.focusedSession?.selectedItems.isEmpty ?? true) && !UI.isWantTextInput
    }
    let canEjectOrDisconnect: () -> Bool = {
        if case .mountedVolumes = appState._focusedWindow {
            return appState.fskitService.selectedMountEntry != nil
        }
        return appState.focusedSession != nil
    }
    let canMountCurrentInFinder: () -> Bool = {
        appState.fskitService.extensionStatus.isWorking && appState.activeBrowserSession != nil
    }

    let upArrowShortcut = String(UnicodeScalar(NSUpArrowFunctionKey)!)
    let backspaceShortcut = String(UnicodeScalar(NSBackspaceCharacter)!)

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
            AppFonts.load(dpiScale: dpiScale)
            appState.applyCurrentScheme()
            appState.applyCurrentAppearance()
            appState.startObservingSystemAppearance()
            let isCapturing = ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_DIR"]?.isEmpty == false
                || ProcessInfo.processInfo.environment["AFTERTALK_IDLE_PURITY_CHECK"] == "1"
            let isWaylandDemo = ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_DEMO"] == "1"
            if !appState.showWidgetGallery && !isCapturing {
                statusBar.start()
            }
            if !isCapturing {
                appState.routerService.onRouterStateChanged = { [weak appState] router in
                    appState?.p2pService.attachRouter(router)
                }
                appState.fileSharingService.onServerStateChanged = { [weak appState] core in
                    appState?.p2pService.attachAFPServer(core)
                }
                appState.fileSharingService.p2pManagerProvider = { [weak appState] in
                    appState?.p2pService.manager
                }
                if !appState.showWidgetGallery && !isWaylandDemo {
                    appState.sendLaunchTelemetryIfNeeded()
                    appState.checkForUpdatesOnLaunchIfNeeded()
                    if let resumeStep = appState.consumePendingApplicationsResume() {
                        appState.openSetupWizard(hideMainWindows: true, initialStep: resumeStep)
                    } else if !appState.hasCompletedSetupWizard || appState.showSetupWizard {
                        appState.openSetupWizard(hideMainWindows: true)
                    } else {
                        if appState.isChooserBodyVisible {
                            appState.autoStartDiscoveryIfNeeded()
                        }
                        appState.startPersistedBackgroundServices()
                    }
                }
            }
            ScreenshotCapture.startIfRequested(appState: appState)
        },
        onAbout: {
            appState.openAboutDialog()
        },
        onCheckForUpdates: {
            #if AFTERTALK_MAC_APP_STORE
            return nil
            #else
            guard appState.updateService.showsUpdateUI else { return nil }
            return { appState.checkForUpdates() }
            #endif
        }(),
        onSettings: {
            appState.openSettingsWindow()
        },
        onWillTerminate: {
            appState.persistMainWindowExpandedSize()
            statusBar.stop()
            appState.stopTelemetryHeartbeat()
            appState.updateService.stop()
            appState.mcpService.stop(persistStop: false)
            appState.disconnectAll()
        }
    ) {
        NativeMenu("File") {
            NativeMenuItem("Chooser...", shortcut: "k") {
                appState.openChooserWindow()
            }
            NativeMenuItem("Setup Assistant...") {
                appState.openSetupWizard()
            }
            NativeMenuItem("Server Address...", shortcut: "k", modifiers: [.command, .shift]) {
                appState.openServerAddressModal()
            }
            NativeMenuItem("Open Disk Image...") {
                let urls = PlatformBridge.chooseOpenURLs(
                    title: "Open Classic Mac Disk Image",
                    prompt: "Open",
                    canChooseFiles: true,
                    canChooseDirectories: false,
                    allowsMultipleSelection: false
                )
                if let url = urls.first {
                    appState.openLocalDiskImage(url: url)
                }
            }
            NativeMenu("Saved Servers") {
                NativeMenuDynamic {
                    if appState.savedServerStore.servers.isEmpty {
                        NativeMenuItem("No Saved Servers", isEnabled: { false }) {}
                    } else {
                        for saved in appState.savedServerStore.servers {
                            NativeMenuItem(PlatinumForm.formatSavedServer(saved)) {
                                appState.connectSavedServer(saved)
                            }
                        }
                    }
                }
            }
            NativeMenuItem("Mount in Finder", isEnabled: canMountCurrentInFinder) {
                appState.mountFocusedSessionInFinder()
            }
            NativeMenuItem("Put Away / Eject", shortcut: "e", isEnabled: canEjectOrDisconnect) {
                if case .mountedVolumes = appState._focusedWindow,
                   let entry = appState.fskitService.selectedMountEntry {
                    appState.fskitService.unmountVolume(entry)
                } else {
                    appState.disconnectFocusedSession()
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("New Folder...", shortcut: "n", isEnabled: hasBrowser) {
                appState.focusedSession?.showNewFolderDialog = true
            }
            NativeMenuItem("Open", shortcut: "o", isEnabled: hasSelection) {
                guard let session = appState.focusedSession else { return }
                for item in session.selectedItems {
                    if item.isDirectory {
                        session.openFolderInNewWindow(item, appState: appState)
                    } else {
                        session.openContentViewer(for: item)
                    }
                }
            }
            NativeMenuItem("Open Enclosing Folder", shortcut: upArrowShortcut, isEnabled: canOpenParent) {
                appState.focusedSession?.openEnclosingFolder(appState: appState)
            }
            NativeMenuItem("Get Info", shortcut: "i", isEnabled: hasBrowser) {
                if let session = appState.focusedSession {
                    if session.selectedItems.isEmpty {
                        appState.openConnectionInfo(for: session)
                    } else {
                        for item in session.selectedItems {
                            appState.openGetInfo(item: item, session: session)
                        }
                    }
                }
            }
            NativeMenuItem("Connection Info...", isEnabled: hasBrowser) {
                if let session = appState.focusedSession {
                    appState.openConnectionInfo(for: session)
                }
            }
            NativeMenuItem("Duplicate", shortcut: "d", isEnabled: {
                hasSelection() && appState.focusedSession?.isTransferring == false
            }) {
                guard let session = appState.focusedSession else { return }
                session.duplicateItems(session.selectedItems)
            }
            NativeMenuSeparator()
            NativeMenuItem("Download...", isEnabled: {
                hasSelection() && appState.focusedSession?.isTransferring == false
            }) {
                guard let session = appState.focusedSession else { return }
                let selected = session.selectedItems
                guard !selected.isEmpty else { return }
                if selected.count == 1, let single = selected.first, !single.isDirectory {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = single.name
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        session.downloadItem(single, to: url)
                    }
                } else {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    panel.prompt = "Download Here"
                    if panel.runModal() == .OK, let dirURL = panel.url {
                        session.downloadItems(selected, to: dirURL)
                    }
                }
            }
            NativeMenuItem("Upload...", isEnabled: {
                hasBrowser() && appState.focusedSession?.isTransferring == false
            }) {
                guard let session = appState.focusedSession else { return }
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = true
                panel.prompt = "Upload"
                if panel.runModal() == .OK, !panel.urls.isEmpty {
                    session.uploadURLs(panel.urls, autoDecodeArchives: appState.autoDecodeArchivesOnUpload)
                }
            }
            NativeMenuItem("Export as MacBinary (.bin)...", isEnabled: {
                hasSingleFileSelection() && appState.focusedSession?.isTransferring == false
            }) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem,
                      !item.isDirectory else { return }
                if let url = PlatformBridge.chooseSaveURL(title: "Export as MacBinary", defaultName: "\(item.name).bin") {
                    session.exportAsMacBinary(item, to: url)
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("View Contents", isEnabled: hasSingleFileSelection) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem else { return }
                session.openContentViewer(for: item)
            }
            NativeMenuItem("View Resources", isEnabled: hasSingleResourceForkFile) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem else { return }
                session.openResourceViewer(for: item)
            }
            NativeMenuSeparator()
            NativeMenuItem("Close Window", shortcut: "w") {
                appState.closeCurrentWindow()
            }
        }
        NativeMenu("Edit") {
            NativeMenuItem("Cut", shortcut: "x", isEnabled: { UI.isWantTextInput }) {
                UI.sendTextEditShortcut(ImGuiKey_X)
            }
            NativeMenuItem("Copy", shortcut: "c", isEnabled: {
                canCopyFiles() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_C)
                } else if let session = appState.focusedSession, !session.selectedItems.isEmpty {
                    let first = session.selectedItems[0]
                    appState.fileClipboard = FileClipboard(
                        client: session.client,
                        volumeID: session.volumeID,
                        sourceDirectoryID: session.directoryID(for: first),
                        items: session.selectedItems
                    )
                }
            }
            NativeMenuItem("Paste", shortcut: "v", isEnabled: {
                canPasteFiles() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_V)
                } else if let session = appState.focusedSession, let clip = appState.fileClipboard {
                    session.pasteItems(from: clip)
                }
            }
            NativeMenuItem("Select All", shortcut: "a", isEnabled: {
                hasBrowser() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_A)
                } else {
                    appState.focusedSession?.selectAll()
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("Rename...", isEnabled: { hasSingleSelection() && !UI.isWantTextInput }) {
                appState.focusedSession?.showRenameDialog = true
            }
            NativeMenuItem("Delete...", shortcut: backspaceShortcut, isEnabled: { hasSelection() && !UI.isWantTextInput }) {
                appState.focusedSession?.showDeleteDialog = true
            }
        }
        NativeMenu("View") {
            NativeMenuItem("as Icons", isEnabled: hasAnyFinderWindow,
                           isChecked: {
                appState.focusedSession?.viewMode == .icon || appState.focusedDiskImageSession?.viewMode == .icon
            }) {
                appState.focusedSession?.viewMode = .icon
                appState.focusedDiskImageSession?.viewMode = .icon
            }
            NativeMenuItem("as List", isEnabled: hasAnyFinderWindow,
                           isChecked: {
                appState.focusedSession?.viewMode == .list || appState.focusedDiskImageSession?.viewMode == .list
            }) {
                appState.focusedSession?.viewMode = .list
                appState.focusedDiskImageSession?.viewMode = .list
            }
            NativeMenuSeparator()
            NativeMenuItem("by Name", isEnabled: hasAnyFinderWindow,
                           isChecked: {
                appState.focusedSession?.sortColumn == .name || appState.focusedDiskImageSession?.sortColumn == .name
            }) {
                appState.focusedSession?.sortColumn = .name
                appState.focusedSession?.sortAscending = true
                appState.focusedSession?.resort()
                appState.focusedDiskImageSession?.sortColumn = .name
                appState.focusedDiskImageSession?.sortAscending = true
                appState.focusedDiskImageSession?.resort()
            }
            NativeMenuItem("by Size", isEnabled: hasAnyFinderWindow,
                           isChecked: {
                appState.focusedSession?.sortColumn == .size || appState.focusedDiskImageSession?.sortColumn == .size
            }) {
                appState.focusedSession?.sortColumn = .size
                appState.focusedSession?.sortAscending = false
                appState.focusedSession?.resort()
                appState.focusedDiskImageSession?.sortColumn = .size
                appState.focusedDiskImageSession?.sortAscending = false
                appState.focusedDiskImageSession?.resort()
            }
            NativeMenuItem("by Kind", isEnabled: hasAnyFinderWindow,
                           isChecked: {
                appState.focusedSession?.sortColumn == .kind || appState.focusedDiskImageSession?.sortColumn == .kind
            }) {
                appState.focusedSession?.sortColumn = .kind
                appState.focusedSession?.sortAscending = true
                appState.focusedSession?.resort()
                appState.focusedDiskImageSession?.sortColumn = .kind
                appState.focusedDiskImageSession?.sortAscending = true
                appState.focusedDiskImageSession?.resort()
            }
            NativeMenuItem("by Date", isEnabled: hasAnyFinderWindow,
                           isChecked: {
                appState.focusedSession?.sortColumn == .date || appState.focusedDiskImageSession?.sortColumn == .date
            }) {
                appState.focusedSession?.sortColumn = .date
                appState.focusedSession?.sortAscending = false
                appState.focusedSession?.resort()
                appState.focusedDiskImageSession?.sortColumn = .date
                appState.focusedDiskImageSession?.sortAscending = false
                appState.focusedDiskImageSession?.resort()
            }
            NativeMenuSeparator()
            NativeMenuItem("Clean Up", isEnabled: {
                appState.focusedSession?.viewMode == .icon
            }) {
                guard let session = appState.focusedSession else { return }
                let cols: Int = {
                    if let rect = session.lastScreenRect {
                        return max(1, Int((rect.maxX - rect.minX) / 90.0))
                    }
                    return 5
                }()
                session.cleanUpIcons(columns: cols)
            }
            NativeMenuItem("Refresh", shortcut: "r", isEnabled: hasBrowser) {
                appState.focusedSession?.refresh()
            }
            NativeMenuItem("Show Invisible Files", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.showInvisibleFiles == true }) {
                guard let session = appState.focusedSession else { return }
                session.showInvisibleFiles = !session.showInvisibleFiles
                session.resort()
            }
            NativeMenuSeparator()
            NativeMenuItem("Compact Mode (Zoom)", shortcut: "0",
                           isChecked: { appState.isMainWindowCompact }) {
                appState.toggleMainWindowCompactMode()
            }
            NativeMenuItem("Customize Toolbar...") {
                appState.openCustomizeToolbarDialog()
            }
            NativeMenuSeparator()
            NativeMenu("Appearance") {
                NativeMenuItem("System", isChecked: { appState.currentAppearanceMode == .system }) {
                    appState.selectAppearanceMode(.system)
                }
                NativeMenuItem("Light", isChecked: { appState.currentAppearanceMode == .light }) {
                    appState.selectAppearanceMode(.light)
                }
                NativeMenuItem("Dark", isChecked: { appState.currentAppearanceMode == .dark }) {
                    appState.selectAppearanceMode(.dark)
                }
            }
        }
        NativeMenu("Network") {
            NativeMenuItem("Mounted Volumes...") {
                appState.openMountedVolumesWindow()
            }
            NativeMenuItem("AppleShare Activity...") {
                appState.openAppleShareActivityWindow()
            }
            NativeMenuItem("Printing Activity...") {
                appState.openPrintersWindow()
            }
            NativeMenuItem("Printing Settings...") {
                appState.openPrintingSettingsWindow()
            }
            NativeMenuItem("MacIP Gateway Settings...") {
                appState.openMacIPSettingsWindow()
            }
            NativeMenuItem("Network Time Settings...") {
                appState.openTimeSettingsWindow()
            }
            NativeMenuItem("Retro Proxy Settings...") {
                appState.openRetroProxySettingsWindow()
            }
            NativeMenuItem("Proxy Activity...") {
                appState.openRetroProxyLogWindow()
            }
            NativeMenuItem("NetBoot Settings...") {
                appState.openNetBootSettingsWindow()
            }
            NativeMenuItem("NetBoot Activity...") {
                appState.openNetBootActivityWindow()
            }
            NativeMenuItem("Dial-In Settings...") {
                appState.openARAPSettingsWindow()
            }
            NativeMenuItem("Dial-In Activity...") {
                appState.openARAPActivityWindow()
            }
            NativeMenuItem("Peers Settings...") {
                appState.openP2PSettingsWindow()
            }
            NativeMenuItem("Peers Activity...") {
                appState.openP2PActivityWindow()
            }
            NativeMenuItem("Router Settings...") {
                appState.openRouterSettingsWindow()
            }
            NativeMenuItem("Router Activity...") {
                appState.openRouterActivityWindow()
            }
            NativeMenuSeparator()
            NativeMenuItem("Network Inspector...") {
                appState.openNetworkInspectorWindow()
            }
            NativeMenuItem("Packet Monitor...") {
                appState.openPacketMonitorWindow()
            }
            NativeMenuItem("Program Linking...") {
                appState.openProgramLinkingWindow()
            }
            NativeMenuItem("Script Editor...") {
                appState.openScriptEditorWindow()
            }
            NativeMenuItem("Helper Monitor...") {
                appState.openHelperMonitorWindow()
            }
        }
        NativeMenu("Window") {
            NativeMenuItem("Minimize", shortcut: "m", action: #selector(NSWindow.performMiniaturize(_:)))
            NativeMenuItem("Zoom") {
                appState.toggleMainWindowCompactMode()
            }
            NativeMenuSeparator()
            NativeMenuItem("Bring All to Front") {
                Application.bringAllWindowsToFront()
            }
            NativeMenuDynamic {
                let hasViewers = appState.browserSessions.contains { $0.showTextViewer || $0.showResourceViewer }
                let anyOpen = appState.showMainWindow || appState.loginServer != nil || appState.volumeSelectState != nil
                    || appState.hasOpenBrowser || hasViewers || appState.hasAnyUtilityWindowOpen
                    || appState.getInfoWindows.contains(where: \.isOpen)
                if anyOpen {
                    NativeMenuSeparator()
                }
                if appState.showSetupWizard {
                    NativeMenuItem("AfterTalk Setup Assistant", isChecked: {
                        if case .setupWizard = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.setupWizard)
                    }
                }
                if appState.showMainWindow {
                    NativeMenuItem("AfterTalk", isChecked: {
                        if case .mainWindow = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.main)
                    }
                }
                if appState.loginServer != nil {
                    NativeMenuItem("Connect to Server", isChecked: {
                        if case .login = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.login)
                    }
                }
                if appState.volumeSelectState != nil {
                    NativeMenuItem("Select Volume", isChecked: {
                        if case .volumeSelect = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.volumeSelect)
                    }
                }
                if appState.showSettings {
                    NativeMenuItem("Settings", isChecked: {
                        if case .settings = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.settings)
                    }
                }
                if appState.showCustomizeToolbar {
                    NativeMenuItem("Customize Toolbar", isChecked: {
                        if case .customizeToolbar = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.customizeToolbar)
                    }
                }
                if appState.showAppleShareActivity {
                    NativeMenuItem("AppleShare Activity", isChecked: {
                        if case .appleShareActivity = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.appleShareActivity)
                    }
                }
                if appState.showPrinters {
                    NativeMenuItem("Printing Activity", isChecked: {
                        if case .printers = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.printers)
                    }
                }
                if appState.showMountedVolumes {
                    NativeMenuItem("Mounted Volumes", isChecked: {
                        if case .mountedVolumes = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.mountedVolumes)
                    }
                }
                if appState.showAppleTalkTools {
                    NativeMenuItem("AppleTalk Tools", isChecked: {
                        if case .appleTalkTools = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
                    }
                }
                if appState.showP2PActivity {
                    NativeMenuItem("Peers Activity", isChecked: {
                        if case .p2pActivity = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.p2pActivity)
                    }
                }
                if appState.showRouterActivity {
                    NativeMenuItem("Router Activity", isChecked: {
                        if case .routerActivity = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.routerActivity)
                    }
                }
                if appState.showRetroProxyLog {
                    NativeMenuItem("Proxy Activity", isChecked: {
                        if case .retroProxyLog = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
                    }
                }
                if appState.showNetBootActivity {
                    NativeMenuItem("NetBoot Activity", isChecked: {
                        if case .netBootActivity = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.netBootActivity)
                    }
                }
                if appState.showARAPActivity {
                    NativeMenuItem("Dial-In Activity", isChecked: {
                        if case .arapActivity = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.arapActivity)
                    }
                }
                if appState.showMCPActivity {
                    NativeMenuItem("MCP Activity", isChecked: {
                        if case .mcpActivity = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.mcpActivity)
                    }
                }
                if appState.showMCPAgentInstructions {
                    NativeMenuItem("Agent Setup Instructions", isChecked: {
                        if case .mcpAgentInstructions = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.mcpAgentInstructions)
                    }
                }
                if appState.showProgramLinking {
                    NativeMenuItem("Program Linking", isChecked: {
                        if case .programLinking = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.programLinking)
                    }
                }
                if appState.showScriptEditor {
                    NativeMenuItem("Script Editor", isChecked: {
                        if case .scriptEditor = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.scriptEditor)
                    }
                }
                for remoteWin in appState.anaService.remoteWindows where remoteWin.isOpen {
                    NativeMenuItem(remoteWin.windowTitle, isChecked: {
                        if case .anaRemoteScreen(let w) = appState._focusedWindow { return w === remoteWin }
                        return false
                    }) {
                        SetWindowFocus.now(remoteWin.windowID)
                    }
                }
                for chatWin in appState.anaService.chatWindows where chatWin.isOpen {
                    NativeMenuItem(chatWin.windowTitle, isChecked: {
                        if case .anaTextChat(let w) = appState._focusedWindow { return w === chatWin }
                        return false
                    }) {
                        SetWindowFocus.now(chatWin.windowID)
                    }
                }
                for tbWin in appState.timbuktuService.remoteWindows where tbWin.isOpen {
                    NativeMenuItem(tbWin.windowTitle, isChecked: {
                        if case .timbuktuRemoteScreen(let w) = appState._focusedWindow { return w === tbWin }
                        return false
                    }) {
                        SetWindowFocus.now(tbWin.windowID)
                    }
                }
                if appState.showHelperMonitor {
                    NativeMenuItem("Helper Monitor", isChecked: {
                        if case .helperMonitor = appState._focusedWindow { return true }
                        return false
                    }) {
                        SetWindowFocus.now(AfterTalkWindowID.helperMonitor)
                    }
                }
                for session in appState.browserSessions where session.isOpen {
                    NativeMenuItem("\(session.windowTitle) — \(session.serverName)", isChecked: {
                        if case .browser(let s) = appState._focusedWindow { return s === session }
                        return false
                    }) {
                        SetWindowFocus.now("###browser_\(session.id)")
                    }
                    if session.showTextViewer {
                        NativeMenuItem("\(session.textViewerFileName) — Contents", isChecked: {
                            if case .textViewer(let s) = appState._focusedWindow { return s === session }
                            return false
                        }) {
                            SetWindowFocus.now("###textviewer_\(session.id)")
                        }
                    }
                    if session.showResourceViewer {
                        NativeMenuItem("\(session.resourceViewerFileName) — Resources", isChecked: {
                            if case .resourceViewer(let s) = appState._focusedWindow { return s === session }
                            return false
                        }) {
                            SetWindowFocus.now("###rsrcviewer_\(session.id)")
                        }
                    }
                }
                for diskSession in appState.diskImageSessions where diskSession.isOpen {
                    NativeMenuItem("\(diskSession.windowTitle) (Disk Image)", isChecked: {
                        if case .diskImage(let s) = appState._focusedWindow { return s === diskSession }
                        return false
                    }) {
                        SetWindowFocus.now("###diskimage_\(diskSession.id)")
                    }
                    if diskSession.showContentViewer {
                        NativeMenuItem("\(diskSession.contentViewerFileName) — Contents", isChecked: {
                            if case .diskImageContentViewer(let s) = appState._focusedWindow { return s === diskSession }
                            return false
                        }) {
                            SetWindowFocus.now("###dimg_text_\(diskSession.id)")
                        }
                    }
                    if diskSession.showResourceViewer {
                        NativeMenuItem("\(diskSession.resourceViewerFileName) — Resources", isChecked: {
                            if case .diskImageResourceViewer(let s) = appState._focusedWindow { return s === diskSession }
                            return false
                        }) {
                            SetWindowFocus.now("###dimg_rsrc_\(diskSession.id)")
                        }
                    }
                }
                for entry in appState.getInfoWindows where entry.isOpen {
                    NativeMenuItem("\(entry.item.name) Info", isChecked: {
                        if case .getInfo(let e) = appState._focusedWindow { return e === entry }
                        return false
                    }) {
                        SetWindowFocus.now("###getinfo_\(entry.windowID)")
                    }
                }
            }
        }
    }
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
            AppFonts.load(dpiScale: dpiScale)
            appState.applyCurrentScheme()
            appState.applyCurrentAppearance()
            appState.startObservingSystemAppearance()
            let isCapturing = ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_DIR"]?.isEmpty == false
                || ProcessInfo.processInfo.environment["AFTERTALK_IDLE_PURITY_CHECK"] == "1"
            let isWaylandDemo = ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_DEMO"] == "1"
            if !appState.showWidgetGallery && !isCapturing {
                statusBar.start()
            }
            if !isCapturing {
                appState.routerService.onRouterStateChanged = { [weak appState] router in
                    appState?.p2pService.attachRouter(router)
                }
                appState.fileSharingService.onServerStateChanged = { [weak appState] core in
                    appState?.p2pService.attachAFPServer(core)
                }
                appState.fileSharingService.p2pManagerProvider = { [weak appState] in
                    appState?.p2pService.manager
                }
                if !appState.showWidgetGallery && !isWaylandDemo {
                    appState.sendLaunchTelemetryIfNeeded()
                    appState.checkForUpdatesOnLaunchIfNeeded()
                    if let resumeStep = appState.consumePendingApplicationsResume() {
                        appState.openSetupWizard(hideMainWindows: true, initialStep: resumeStep)
                    } else if !appState.hasCompletedSetupWizard || appState.showSetupWizard {
                        appState.openSetupWizard(hideMainWindows: true)
                    } else {
                        if appState.isChooserBodyVisible {
                            appState.autoStartDiscoveryIfNeeded()
                        }
                        appState.startPersistedBackgroundServices()
                    }
                }
            }
            ScreenshotCapture.startIfRequested(appState: appState)
        },
        onWillTerminate: {
            appState.persistMainWindowExpandedSize()
            statusBar.stop()
            appState.stopTelemetryHeartbeat()
            appState.updateService.stop()
            appState.mcpService.stop(persistStop: false)
            appState.disconnectAll()
        }
    )
    #endif
}
#endif

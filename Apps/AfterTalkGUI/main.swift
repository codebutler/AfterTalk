// main.swift
// AfterTalkGUI
//
// AfterTalk GUI - Classic Mac OS 9 Chooser + Finder experience
// Built with SwiftImGui (Dear ImGui + Metal + Mac OS 9 Platinum CDEF/WDEF)

import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore
import AppKit

// MARK: - Main Scene

struct AfterTalkScene: Scene {
    let state: AppState

    nonisolated func render() {
        MainActor.assumeIsolated {
            _render()
        }
    }

    @MainActor
    private func _render() {
        // Load system icon textures on first frame (Metal device is ready by now)
        SystemIconTextures.shared.loadAll()

        state._focusedGetInfo = nil

        // Render Platinum Widget Gallery if open
        if state.showWidgetGallery {
            WidgetGalleryScreen(appState: state).render()
        }

        // Render Chooser window if open
        if state.showChooser {
            ChooserScreen(state: state).render()
            if !state.showChooser {
                state.stopDiscovery()
            }
        }

        // Render Login dialog if connecting to a new server
        if let server = state.loginServer {
            LoginScreen(state: state, server: server).render()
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

        // Render all open Get Info windows
        for entry in state.getInfoWindows {
            if entry.isOpen {
                GetInfoDialog(entry: entry, appState: state).render()
            }
        }
        state.getInfoWindows.removeAll { !$0.isOpen }

        // If all windows were closed, bring back Chooser so the user is never stranded
        if !state.showChooser && !state.showWidgetGallery && state.loginServer == nil && state.volumeSelectState == nil && state.browserSessions.isEmpty {
            state.openChooserWindow()
        }

        // Global dialogs (shown on top of any screen)
        ConnectingDialog(state: state).render()
        ErrorAlertDialog(state: state).render()
    }
}

// MARK: - Widget Gallery CLI

@MainActor
private func parseWidgetGalleryArgs(into appState: AppState) {
    let args = CommandLine.arguments
    guard args.contains("--widget-gallery") else { return }

    appState.showWidgetGallery = true
    appState.showChooser = false
    appState.currentSchemeIndex = 0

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
    let appState = AppState()
    appState.refreshInterfaces()
    parseWidgetGalleryArgs(into: appState)
    let scene = AfterTalkScene(state: appState)

    // Wire OS Finder file drag-and-drop -> upload into focused browser window
    Application.onDropFile = { url in
        guard let session = appState.focusedSession else { return }
        session.uploadURLs([url])
    }

    // Menu enablement predicates
    let hasBrowser: () -> Bool = { appState.focusedSession != nil }
    let hasSelection: () -> Bool = { !(appState.focusedSession?.selectedItems.isEmpty ?? true) }
    let hasSingleSelection: () -> Bool = { appState.focusedSession?.selectedItems.count == 1 }
    let hasSingleFileSelection: () -> Bool = {
        guard let items = appState.focusedSession?.selectedItems,
              items.count == 1, let first = items.first else { return false }
        return !first.isDirectory
    }
    let canOpenParent: () -> Bool = { appState.focusedSession?.canOpenEnclosingFolder == true }
    let canPasteFiles: () -> Bool = {
        appState.focusedSession != nil && appState.fileClipboard != nil && !UI.isWantTextInput
    }
    let canCopyFiles: () -> Bool = {
        !(appState.focusedSession?.selectedItems.isEmpty ?? true) && !UI.isWantTextInput
    }

    let upArrowShortcut = String(UnicodeScalar(NSUpArrowFunctionKey)!)
    let backspaceShortcut = String(UnicodeScalar(NSBackspaceCharacter)!)

    let app = Application()
    app.showsMainWindow = appState.showWidgetGallery
    if appState.showWidgetGallery {
        app.initialWindowSize = NSSize(width: 1280, height: 760)
    }
    app.run(
        scene,
        onConfigure: { dpiScale in
            AppFonts.load(dpiScale: dpiScale)
            if appState.showWidgetGallery {
                platinumSchemes[0].apply()
                // Keep the gallery in the main Metal framebuffer so it can be
                // dumped to PNG without Screen Recording permission.
                let io = ImGui.GetIO()
                io.pointee.ConfigFlags &= ~Int32(ImGuiConfigFlags_ViewportsEnable.rawValue)
            } else {
                appState.applyCurrentScheme()
            }
            ScreenshotCapture.startIfRequested(appState: appState)
        },
        onWillTerminate: {
            appState.disconnectAll()
        }
    ) {
        NativeMenu("File") {
            NativeMenuItem("Connect to Server...", shortcut: "k") {
                appState.openChooserWindow()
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
            NativeMenuItem("Get Info", shortcut: "i", isEnabled: hasSelection) {
                if let session = appState.focusedSession, let item = session.selectedItem {
                    appState.openGetInfo(item: item, session: session)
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
                    session.uploadURLs(panel.urls)
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("View Contents", isEnabled: hasSingleFileSelection) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem else { return }
                session.openContentViewer(for: item)
            }
            NativeMenuItem("View Resources", isEnabled: hasSingleFileSelection) {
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
            NativeMenuItem("Cut", shortcut: "x", action: #selector(NSText.cut(_:)))
            NativeMenuItem("Copy", shortcut: "c", isEnabled: {
                canCopyFiles() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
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
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                } else if let session = appState.focusedSession, let clip = appState.fileClipboard {
                    session.pasteItems(from: clip)
                }
            }
            NativeMenuItem("Select All", shortcut: "a", isEnabled: {
                hasBrowser() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                } else {
                    appState.focusedSession?.selectAll()
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("Rename...", isEnabled: hasSingleSelection) {
                appState.focusedSession?.showRenameDialog = true
            }
            NativeMenuItem("Delete...", shortcut: backspaceShortcut, isEnabled: hasSelection) {
                appState.focusedSession?.showDeleteDialog = true
            }
        }
        NativeMenu("View") {
            NativeMenuItem("as Icons", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.viewMode == .icon }) {
                appState.focusedSession?.viewMode = .icon
            }
            NativeMenuItem("as List", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.viewMode == .list }) {
                appState.focusedSession?.viewMode = .list
            }
            NativeMenuSeparator()
            NativeMenuItem("by Name", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.sortColumn == .name }) {
                appState.focusedSession?.sortColumn = .name
                appState.focusedSession?.sortAscending = true
                appState.focusedSession?.resort()
            }
            NativeMenuItem("by Size", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.sortColumn == .size }) {
                appState.focusedSession?.sortColumn = .size
                appState.focusedSession?.sortAscending = false
                appState.focusedSession?.resort()
            }
            NativeMenuItem("by Kind", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.sortColumn == .kind }) {
                appState.focusedSession?.sortColumn = .kind
                appState.focusedSession?.sortAscending = true
                appState.focusedSession?.resort()
            }
            NativeMenuItem("by Date", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.sortColumn == .date }) {
                appState.focusedSession?.sortColumn = .date
                appState.focusedSession?.sortAscending = false
                appState.focusedSession?.resort()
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
            NativeMenu("Appearance") {
                for (index, scheme) in platinumSchemes.enumerated() {
                    NativeMenuItem(scheme.name, isChecked: { appState.currentSchemeIndex == index }) {
                        appState.selectScheme(index)
                    }
                }
            }
        }
        NativeMenu("Window") {
            NativeMenuItem("Chooser", isChecked: { appState.showChooser }) {
                appState.openChooserWindow()
            }
            NativeMenuItem("Widget Gallery", isChecked: { appState.showWidgetGallery }) {
                appState.showWidgetGallery = true
            }
            NativeMenuItem("Bring All to Front") {
                Application.bringAllWindowsToFront()
            }
            NativeMenuDynamic {
                if appState.browserSessions.contains(where: \.isOpen) || appState.getInfoWindows.contains(where: \.isOpen) {
                    NativeMenuSeparator()
                }
                for session in appState.browserSessions where session.isOpen {
                    NativeMenuItem("\(session.windowTitle) — \(session.serverName)", isChecked: { appState._focusedSession === session }) {
                        SetWindowFocus.now("###browser_\(session.id)")
                    }
                }
                for entry in appState.getInfoWindows where entry.isOpen {
                    NativeMenuItem("\(entry.item.name) Info", isChecked: { appState._focusedGetInfo === entry }) {
                        SetWindowFocus.now("###getinfo_\(entry.windowID)")
                    }
                }
            }
        }
    }
}

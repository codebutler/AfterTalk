// main.swift
// AfterTalkGUI
//
// AfterTalk GUI - Classic Mac OS Chooser + Finder experience
// Built with SwiftImGui (Dear ImGui + Metal)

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

        switch state.screen {
        case .chooser:
            ChooserScreen(state: state).render()

        case .login(let server):
            LoginScreen(state: state, server: server).render()

        case .volumeSelect:
            VolumeSelectScreen(state: state).render()

        case .browsing:
            state._focusedSession = nil
            state._focusedGetInfo = nil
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

            // Render Get Info windows (independent of browser sessions)
            for entry in state.getInfoWindows {
                if entry.isOpen {
                    GetInfoDialog(entry: entry, appState: state).render()
                }
            }
            state.getInfoWindows.removeAll { !$0.isOpen }

            if state.browserSessions.isEmpty {
                state.goBackToChooser()
            }
        }

        // Global dialogs (shown on top of any screen)
        ConnectingDialog(state: state).render()
        ErrorAlertDialog(state: state).render()
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let appState = AppState()
    appState.refreshInterfaces()
    let scene = AfterTalkScene(state: appState)

    // Helper closures for menu items that operate on the focused session
    let hasBrowser: () -> Bool = { if case .browsing = appState.screen { return true }; return false }
    let hasSelection: () -> Bool = { appState.focusedSession?.selectedItem != nil }
    let hasFileSelection: () -> Bool = {
        guard let item = appState.focusedSession?.selectedItem else { return false }
        return !item.isDirectory
    }

    let app = Application()
    app.showsMainWindow = false
    app.run(scene, onConfigure: { dpiScale in
        AppFonts.load(dpiScale: dpiScale)
    }) {
        NativeMenu("File") {
            NativeMenuItem("Connect to Server...", shortcut: "k") {
                appState.goBackToChooser()
                appState.screen = .chooser
            }
            NativeMenuSeparator()
            NativeMenuItem("New Folder...", shortcut: "n", isEnabled: hasBrowser) {
                appState.focusedSession?.showNewFolderDialog = true
            }
            NativeMenuItem("Get Info", shortcut: "i", isEnabled: hasSelection) {
                if let session = appState.focusedSession, let item = session.selectedItem {
                    appState.openGetInfo(item: item, session: session)
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("Download...", isEnabled: hasFileSelection) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem, !item.isDirectory else { return }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = item.name
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let url = panel.url {
                    session.downloadItem(item, to: url)
                }
            }
            NativeMenuItem("Upload...", isEnabled: hasBrowser) {
                guard let session = appState.focusedSession else { return }
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    session.uploadFile(from: url)
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("View Contents", isEnabled: hasFileSelection) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem else { return }
                Task { @MainActor in
                    if let data = await session.readFileHead(item) {
                        session.textViewerFileName = item.name
                        session.textViewerContent = (String(data: data, encoding: .utf8)
                            ?? String(data: data, encoding: .macOSRoman)
                            ?? "(binary data, \(data.count) bytes)")
                            .replacingOccurrences(of: "\r\n", with: "\n")
                            .replacingOccurrences(of: "\r", with: "\n")
                        session.showTextViewer = true
                    }
                }
            }
            NativeMenuItem("View Resources", isEnabled: hasFileSelection) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem else { return }
                let targetDirID = session.currentDirectoryID
                Task { @MainActor in
                    guard let forkRef = try? await session.client.openFork(
                        volumeID: session.volumeID,
                        directoryID: targetDirID,
                        path: item.name,
                        resourceFork: true,
                        accessMode: .readOnly
                    ) else { return }
                    let data = (try? await session.client.read(forkRefNum: forkRef, offset: 0, length: 4096)) ?? Data()
                    try? await session.client.closeFork(forkRef)
                    session.setResourceViewer(data: data, fileName: item.name)
                }
            }
            NativeMenuSeparator()
            NativeMenuItem("Close Window", shortcut: "w") {
                if case .browsing = appState.screen {
                    appState.closeCurrentWindow()
                }
            }
        }
        NativeMenu("Edit") {
            NativeMenuItem("Cut", shortcut: "x", action: #selector(NSText.cut(_:)))
            NativeMenuItem("Copy", shortcut: "c", action: #selector(NSText.copy(_:)))
            NativeMenuItem("Paste", shortcut: "v", action: #selector(NSText.paste(_:)))
            NativeMenuItem("Select All", shortcut: "a", action: #selector(NSText.selectAll(_:)))
            NativeMenuSeparator()
            NativeMenuItem("Rename...", isEnabled: hasSelection) {
                appState.focusedSession?.showRenameDialog = true
            }
            NativeMenuItem("Delete", isEnabled: hasSelection) {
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
            NativeMenuItem("Show Invisible Files", isEnabled: hasBrowser,
                           isChecked: { appState.focusedSession?.showInvisibleFiles == true }) {
                guard let session = appState.focusedSession else { return }
                session.showInvisibleFiles = !session.showInvisibleFiles
                session.resort()
            }
            NativeMenuSeparator()
            NativeMenu("Appearance") {
                NativeMenuItem("Silver", isChecked: { appState.currentSchemeIndex == 0 }) {
                    appState.currentSchemeIndex = 0; platinumSchemes[0].apply()
                }
                NativeMenuItem("Azul", isChecked: { appState.currentSchemeIndex == 1 }) {
                    appState.currentSchemeIndex = 1; platinumSchemes[1].apply()
                }
                NativeMenuItem("Black & White", isChecked: { appState.currentSchemeIndex == 2 }) {
                    appState.currentSchemeIndex = 2; platinumSchemes[2].apply()
                }
                NativeMenuItem("Bondi", isChecked: { appState.currentSchemeIndex == 3 }) {
                    appState.currentSchemeIndex = 3; platinumSchemes[3].apply()
                }
                NativeMenuItem("Copper", isChecked: { appState.currentSchemeIndex == 4 }) {
                    appState.currentSchemeIndex = 4; platinumSchemes[4].apply()
                }
                NativeMenuItem("Crimson", isChecked: { appState.currentSchemeIndex == 5 }) {
                    appState.currentSchemeIndex = 5; platinumSchemes[5].apply()
                }
                NativeMenuItem("Emerald", isChecked: { appState.currentSchemeIndex == 6 }) {
                    appState.currentSchemeIndex = 6; platinumSchemes[6].apply()
                }
                NativeMenuItem("French Blue", isChecked: { appState.currentSchemeIndex == 7 }) {
                    appState.currentSchemeIndex = 7; platinumSchemes[7].apply()
                }
                NativeMenuItem("Gold", isChecked: { appState.currentSchemeIndex == 8 }) {
                    appState.currentSchemeIndex = 8; platinumSchemes[8].apply()
                }
                NativeMenuItem("Ivy", isChecked: { appState.currentSchemeIndex == 9 }) {
                    appState.currentSchemeIndex = 9; platinumSchemes[9].apply()
                }
                NativeMenuItem("Lavender", isChecked: { appState.currentSchemeIndex == 10 }) {
                    appState.currentSchemeIndex = 10; platinumSchemes[10].apply()
                }
                NativeMenuItem("Magenta", isChecked: { appState.currentSchemeIndex == 11 }) {
                    appState.currentSchemeIndex = 11; platinumSchemes[11].apply()
                }
                NativeMenuItem("Nutmeg", isChecked: { appState.currentSchemeIndex == 12 }) {
                    appState.currentSchemeIndex = 12; platinumSchemes[12].apply()
                }
                NativeMenuItem("Pistachio", isChecked: { appState.currentSchemeIndex == 13 }) {
                    appState.currentSchemeIndex = 13; platinumSchemes[13].apply()
                }
                NativeMenuItem("Plum", isChecked: { appState.currentSchemeIndex == 14 }) {
                    appState.currentSchemeIndex = 14; platinumSchemes[14].apply()
                }
                NativeMenuItem("Poppy", isChecked: { appState.currentSchemeIndex == 15 }) {
                    appState.currentSchemeIndex = 15; platinumSchemes[15].apply()
                }
                NativeMenuItem("Rose", isChecked: { appState.currentSchemeIndex == 16 }) {
                    appState.currentSchemeIndex = 16; platinumSchemes[16].apply()
                }
                NativeMenuItem("Sapphire", isChecked: { appState.currentSchemeIndex == 17 }) {
                    appState.currentSchemeIndex = 17; platinumSchemes[17].apply()
                }
                NativeMenuItem("Sunny", isChecked: { appState.currentSchemeIndex == 18 }) {
                    appState.currentSchemeIndex = 18; platinumSchemes[18].apply()
                }
                NativeMenuItem("Teal", isChecked: { appState.currentSchemeIndex == 19 }) {
                    appState.currentSchemeIndex = 19; platinumSchemes[19].apply()
                }
                NativeMenuItem("Turquoise", isChecked: { appState.currentSchemeIndex == 20 }) {
                    appState.currentSchemeIndex = 20; platinumSchemes[20].apply()
                }
            }
        }
    }
}

import AfterTalkChat
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPProtocol
#if os(macOS)
import AppKit
#endif

/// The app's menus. macOS shows them in the system menu bar and the browser build at the top of the page,
/// so a menu command is added or changed here only.
@MainActor
struct AppMenuBar {
    let appState: AppState

    /// The menus after the application menu, from File to Window.
    static func menus(for appState: AppState) -> [any MenuBarElement] {
        let bar = AppMenuBar(appState: appState)
        return [bar.fileMenu, bar.editMenu, bar.styleMenu, bar.viewMenu, bar.networkMenu, bar.windowMenu]
    }

    /// The application menu, for hosts where the system does not make one.
    static func applicationMenu(for appState: AppState) -> MenuBarMenu {
        MenuBarMenu("AfterTalk") {
            MenuBarItem("About AfterTalk") {
                appState.openAboutDialog()
            }
            MenuBarSeparator()
            MenuBarItem("Settings...", shortcut: ",") {
                appState.openSettingsWindow()
            }
        }
    }

    // Which commands apply. Those on files need a focused file browser window.

    private var session: BrowserSession? { appState.focusedSession }
    private func hasBrowser() -> Bool { session != nil }
    private func hasAnyFinderWindow() -> Bool { session != nil || appState.focusedDiskImageSession != nil }
    private func hasSelection() -> Bool { !(session?.selectedItems.isEmpty ?? true) }
    private func hasSingleSelection() -> Bool { session?.selectedItems.count == 1 }
    private func hasSingleFileSelection() -> Bool { session?.selectedFile != nil }
    private func hasSingleResourceForkFile() -> Bool { (session?.selectedFile?.resourceForkLength ?? 0) > 0 }
    private func canOpenParent() -> Bool { session?.canOpenEnclosingFolder == true }
    private func canChangeFiles() -> Bool { session?.isReadOnly == false }
    private func canStartUpload() -> Bool { canChangeFiles() && session?.isTransferring == false }
    private func canPasteFiles() -> Bool {
        canStartUpload() && appState.fileClipboard != nil && !UI.isWantTextInput
    }
    private func canCopyFiles() -> Bool { hasSelection() && !UI.isWantTextInput }
    private func canEjectOrDisconnect() -> Bool {
        if case .mountedVolumes = appState._focusedWindow {
            return appState.fskitService.selectedMountEntry != nil
        }
        return hasBrowser()
    }
    private func canMountCurrentInFinder() -> Bool {
        appState.fskitService.extensionStatus.isWorking && appState.activeBrowserSession != nil
    }
    private func hasMapSelection() -> Bool {
        guard case .mainWindow = appState._focusedWindow else { return false }
        return appState.mainWindowViewMode == .map
            && !appState.isMainWindowCompact
            && appState.networkMapState.selectedNodeID != nil
    }

    /// The message that the user writes, if it can have styles.
    private var styleInput: StyleInput? {
        guard case .chatRoom(let window) = appState._focusedWindow, window.isOpen, window.canStyle else { return nil }
        return window.styleInput
    }
    private func canStyle() -> Bool { styleInput != nil }

    // MARK: - Menus

    private var fileMenu: MenuBarMenu {
        MenuBarMenu("File") {
            if !PlatformCapabilities.isBrowserHosted {
                MenuBarItem("Switch Host...") {
                    appState.remoteHost.openSwitcher()
                }
                MenuBarSeparator()
            }
            MenuBarItem("Connect to Server...", shortcut: "k") {
                appState.openServerAddressModal()
            }
            MenuBarItem("Chooser...") {
                appState.openChooserWindow()
            }
            MenuBarItem("Setup Assistant...") {
                appState.openSetupWizard()
            }
            MenuBarItem("Open Disk Image...") {
                PlatformBridge.chooseOpenURLsAsync(
                    title: "Open Classic Mac Disk Image",
                    prompt: "Open",
                    canChooseFiles: true,
                    canChooseDirectories: false,
                    allowsMultipleSelection: false
                ) { urls in
                    if let url = urls.first {
                        appState.openLocalDiskImage(url: url)
                    }
                }
            }
            MenuBarMenu("Saved Servers") {
                MenuBarDynamic {
                    if appState.savedServerStore.servers.isEmpty {
                        MenuBarItem("No Saved Servers", isEnabled: { false }) {}
                    } else {
                        for saved in appState.savedServerStore.servers {
                            MenuBarItem(PlatinumForm.formatSavedServer(saved)) {
                                appState.connectSavedServer(saved)
                            }
                        }
                    }
                }
            }
            if PlatformCapabilities.supportsDesktopServices {
                MenuBarItem("Mount in Finder", isEnabled: canMountCurrentInFinder) {
                    appState.mountFocusedSessionInFinder()
                }
            }
            MenuBarItem("Put Away / Eject", shortcut: "e", isEnabled: canEjectOrDisconnect) {
                if case .mountedVolumes = appState._focusedWindow,
                   let entry = appState.fskitService.selectedMountEntry {
                    appState.fskitService.unmountVolume(entry)
                } else {
                    appState.disconnectFocusedSession()
                }
            }
            MenuBarSeparator()
            MenuBarItem("New Folder...", shortcut: "n", isEnabled: canChangeFiles) {
                appState.focusedSession?.showNewFolderDialog = true
            }
            MenuBarItem("Open", shortcut: "o", isEnabled: { hasSelection() || hasMapSelection() }) {
                if hasMapSelection(),
                   let selID = appState.networkMapState.selectedNodeID {
                    let snap = appState.buildNetworkMapSnapshot()
                    if let node = snap.node(withID: selID) {
                        appState.triggerPrimaryActionForNetworkMapNode(node)
                        return
                    }
                }
                guard let session = appState.focusedSession else { return }
                session.openItems(session.selectedItems, appState: appState)
            }
            MenuBarItem("Open Enclosing Folder", shortcut: .upArrow, isEnabled: canOpenParent) {
                appState.focusedSession?.openEnclosingFolder(appState: appState)
            }
            MenuBarItem("Get Info", shortcut: "i", isEnabled: {
                // There it is the key for italics.
                if canStyle() { return false }
                return hasBrowser() || hasMapSelection() || appState.hasSelectedChooserItemForGetInfo()
            }) {
                if hasMapSelection(),
                   let selID = appState.networkMapState.selectedNodeID {
                    let snap = appState.buildNetworkMapSnapshot()
                    if let node = snap.node(withID: selID) {
                        appState.openNetworkMapInspector(for: node)
                        return
                    }
                }
                if appState.hasSelectedChooserItemForGetInfo(),
                   case .mainWindow = appState._focusedWindow {
                    appState.openGetInfoForSelectedChooserItem()
                    return
                }
                if let session = appState.focusedSession {
                    if session.selectedItems.isEmpty {
                        appState.openConnectionInfo(for: session)
                    } else {
                        for item in session.selectedItems {
                            appState.openGetInfo(item: item, session: session)
                        }
                    }
                } else if appState.hasSelectedChooserItemForGetInfo() {
                    appState.openGetInfoForSelectedChooserItem()
                }
            }
            MenuBarItem("Connection Info...", isEnabled: hasBrowser) {
                if let session = appState.focusedSession {
                    appState.openConnectionInfo(for: session)
                }
            }
            MenuBarItem("Duplicate", shortcut: "d", isEnabled: {
                hasSelection() && canStartUpload()
            }) {
                guard let session = appState.focusedSession else { return }
                session.duplicateItems(session.selectedItems)
            }
            MenuBarSeparator()
            MenuBarItem("Download...", isEnabled: {
                hasSelection() && appState.focusedSession?.isTransferring == false
            }) {
                guard let session = appState.focusedSession else { return }
                session.askWhereToDownload(session.selectedItems)
            }
            MenuBarItem("Upload...", isEnabled: canStartUpload) {
                appState.focusedSession?.askWhatToUpload(autoDecodeArchives: appState.autoDecodeArchivesOnUpload)
            }
            MenuBarItem("Unpack Local Archive Here...", isEnabled: canStartUpload) {
                appState.focusedSession?.askWhatToUnpackHere()
            }
            MenuBarItem("Export as MacBinary (.bin)...", isEnabled: {
                hasSingleFileSelection() && appState.focusedSession?.isTransferring == false
            }) {
                guard let session = appState.focusedSession, let item = session.selectedItem else { return }
                session.askWhereToExportMacBinary(item)
            }
            MenuBarSeparator()
            MenuBarItem("Quick Look", isEnabled: {
                if case .textViewer(let s) = appState._focusedWindow, s.quickLook.isOpen { return true }
                if case .diskImageContentViewer(let d) = appState._focusedWindow, d.quickLook.isOpen { return true }
                return hasSelection() || !(appState.focusedDiskImageSession?.selectedItems.isEmpty ?? true)
            }) {
                if case .textViewer(let session) = appState._focusedWindow {
                    session.closeContentViewer()
                } else if case .diskImageContentViewer(let diskSession) = appState._focusedWindow {
                    diskSession.closeContentViewer()
                } else if let session = appState.focusedSession {
                    session.toggleQuickLook()
                } else if let diskSession = appState.focusedDiskImageSession {
                    diskSession.toggleQuickLook()
                }
            }
            MenuBarItem("View Contents", isEnabled: hasSingleFileSelection) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem else { return }
                session.openContentViewer(for: item)
            }
            MenuBarItem("View Resources", isEnabled: hasSingleResourceForkFile) {
                guard let session = appState.focusedSession,
                      let item = session.selectedItem else { return }
                session.openResourceViewer(for: item)
            }
            MenuBarSeparator()
            MenuBarItem("Close Window", shortcut: "w") {
                appState.closeCurrentWindow()
            }
        }
    }

    private var editMenu: MenuBarMenu {
        MenuBarMenu("Edit") {
            MenuBarItem("Cut", shortcut: "x", isEnabled: { UI.isWantTextInput }) {
                UI.sendTextEditShortcut(ImGuiKey_X)
            }
            MenuBarItem("Copy", shortcut: "c", isEnabled: {
                canCopyFiles() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_C)
                } else if let session = appState.focusedSession, !session.selectedItems.isEmpty {
                    appState.fileClipboard = session.makeClipboard(for: session.selectedItems)
                }
            }
            MenuBarItem("Paste", shortcut: "v", isEnabled: {
                canPasteFiles() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_V)
                } else if let session = appState.focusedSession, let clip = appState.fileClipboard {
                    session.pasteItems(from: clip)
                }
            }
            MenuBarItem("Select All", shortcut: "a", isEnabled: {
                hasBrowser() || UI.isWantTextInput
            }) {
                if UI.isWantTextInput {
                    UI.sendTextEditShortcut(ImGuiKey_A)
                } else {
                    appState.focusedSession?.selectAll()
                }
            }
            MenuBarSeparator()
            MenuBarItem("Rename...", isEnabled: { hasSingleSelection() && canChangeFiles() && !UI.isWantTextInput }) {
                appState.focusedSession?.showRenameDialog = true
            }
            MenuBarItem("Delete...", shortcut: .delete, isEnabled: { hasSelection() && canChangeFiles() && !UI.isWantTextInput }) {
                appState.focusedSession?.showDeleteDialog = true
            }
            MenuBarSeparator()
            MenuBarItem("Pull Clipboard from Mac", isEnabled: {
                appState.focusedClipboardCapability().canPull
            }) {
                appState.pullFocusedClipboard()
            }
            MenuBarItem("Push Clipboard to Mac", isEnabled: {
                appState.focusedClipboardCapability().canPush
            }) {
                appState.pushFocusedClipboard()
            }
            MenuBarItem("Type Clipboard as Keystrokes", isEnabled: {
                appState.focusedClipboardCapability().canType
            }) {
                appState.typeFocusedClipboard()
            }
        }
    }

    private var styleMenu: MenuBarMenu {
        MenuBarMenu("Style") {
            MenuBarItem("Plain Text", isEnabled: canStyle, isChecked: { styleInput?.current == .plain }) {
                styleInput?.makePlain()
            }
            MenuBarSeparator()
            for face in StyleButtons.faces {
                MenuBarItem(
                    face.title, shortcut: .key(face.letter.lowercased()), isEnabled: canStyle,
                    isChecked: { styleInput?.current.contains(face.style) == true }
                ) { styleInput?.toggle(face.style) }
            }
            MenuBarSeparator()
            MenuBarMenu("Color") {
                for color in [nil] + ChatColor.allCases.map(Optional.some) {
                    MenuBarItem(
                        color?.title ?? "Default", isEnabled: canStyle,
                        isChecked: { styleInput.map { $0.current.color == color } ?? false }
                    ) { styleInput?.setColor(color) }
                }
            }
        }
    }

    private var viewMenu: MenuBarMenu {
        MenuBarMenu("View") {
            viewModeItem("as Icons", .icon)
            viewModeItem("as List", .list)
            MenuBarSeparator()
            sortItem("by Name", .name, ascending: true)
            sortItem("by Size", .size, ascending: false)
            sortItem("by Kind", .kind, ascending: true)
            sortItem("by Date", .date, ascending: false)
            MenuBarSeparator()
            MenuBarItem("Clean Up", isEnabled: {
                appState.focusedSession?.viewMode == .icon
            }) {
                appState.focusedSession?.cleanUpIcons()
            }
            MenuBarItem("Refresh", shortcut: "r", isEnabled: hasBrowser) {
                appState.focusedSession?.refresh()
            }
            MenuBarItem("Show Invisible Files", isEnabled: hasBrowser,
                        isChecked: { appState.focusedSession?.showInvisibleFiles == true }) {
                guard let session = appState.focusedSession else { return }
                session.showInvisibleFiles = !session.showInvisibleFiles
                session.resort()
            }
            MenuBarSeparator()
            MenuBarItem("Network Map", shortcut: "1",
                        isChecked: { !appState.isMainWindowCompact && appState.mainWindowViewMode == .map }) {
                appState.openNetworkMapWindow()
            }
            MenuBarMenu("Network Map Layout") {
                MenuBarItem("Top-Down",
                        isChecked: { appState.networkMapState.orientation == .topDown }) {
                    appState.setNetworkMapOrientation(.topDown)
                }
                MenuBarItem("Left-to-Right",
                        isChecked: { appState.networkMapState.orientation == .leftToRight }) {
                    appState.setNetworkMapOrientation(.leftToRight)
                }
            }
            MenuBarItem("Chooser", shortcut: "2",
                        isChecked: { !appState.isMainWindowCompact && appState.mainWindowViewMode == .chooser }) {
                appState.openChooserWindow()
            }
            MenuBarItem("Compact Mode (Zoom)", shortcut: "0",
                        isChecked: { appState.isMainWindowCompact }) {
                appState.toggleMainWindowCompactMode()
            }
            MenuBarItem("Customize Toolbar...") {
                appState.openCustomizeToolbarDialog()
            }
            MenuBarSeparator()
            MenuBarMenu("Appearance") {
                MenuBarItem("System", isChecked: { appState.appearance.currentMode == .system }) {
                    appState.appearance.selectMode(.system)
                }
                MenuBarItem("Light", isChecked: { appState.appearance.currentMode == .light }) {
                    appState.appearance.selectMode(.light)
                }
                MenuBarItem("Dark", isChecked: { appState.appearance.currentMode == .dark }) {
                    appState.appearance.selectMode(.dark)
                }
            }
            MenuBarMenu("Color Scheme") {
                for (index, scheme) in platinumSchemes.enumerated() {
                    MenuBarItem(scheme.name, isChecked: {
                        !appState.appearance.usesSystemAccent && appState.appearance.schemeIndex == index
                    }) {
                        appState.appearance.selectScheme(index)
                    }
                }
            }
            if PlatformCapabilities.isBrowserHosted {
                MenuBarSeparator()
                MenuBarItem("Platinum Widget Gallery", isChecked: { appState.showWidgetGallery }) {
                    appState.showWidgetGallery.toggle()
                }
            }
        }
    }

    private var networkMenu: MenuBarMenu {
        MenuBarMenu("Network") {
            MenuBarItem("Mounted Volumes...") {
                appState.openMountedVolumesWindow()
            }
            MenuBarItem("AppleShare Activity...") {
                appState.openActivityWindow(of: appState.fileSharingService)
            }
            MenuBarItem("Backups Settings...") {
                appState.openBackupsSettingsWindow()
            }
            MenuBarItem("Backup Activity...") {
                appState.openActivityWindow(of: appState.backupService)
            }
            MenuBarItem("Printing Activity...") {
                appState.openActivityWindow(of: appState.printSharingService)
            }
            MenuBarItem("LaserWriter Utility...") {
                appState.openLaserWriterUtilityWindow()
            }
            MenuBarItem("Printing Settings...") {
                appState.openPrintingSettingsWindow()
            }
            MenuBarItem("MacIP Settings...") {
                appState.openMacIPSettingsWindow()
            }
            MenuBarItem("Time Settings...") {
                appState.openTimeSettingsWindow()
            }
            MenuBarItem("Time Activity...") {
                appState.openActivityWindow(of: appState.timeServerService)
            }
            MenuBarItem("Lobby", isEnabled: { appState.hasLobby }) {
                appState.chatRoomService.openLobby()
            }
            MenuBarItem("Chat Room", isEnabled: { appState.chatRoomService.isRunning }) {
                appState.chatRoomService.openOwnRoom()
            }
            MenuBarItem("Chat Activity...") {
                appState.openActivityWindow(of: appState.chatRoomService)
            }
            MenuBarItem("Chat Settings...") {
                appState.openChatSettingsWindow()
            }
            MenuBarItem("Retro Proxy Settings...") {
                appState.openRetroProxySettingsWindow()
            }
            MenuBarItem("Proxy Activity...") {
                appState.openActivityWindow(of: appState.retroProxyService)
            }
            MenuBarItem("NetBoot Settings...") {
                appState.openNetBootSettingsWindow()
            }
            MenuBarItem("NetBoot Activity...") {
                appState.openActivityWindow(of: appState.netBootService)
            }
            MenuBarItem("Dial-In Settings...") {
                appState.openARAPSettingsWindow()
            }
            MenuBarItem("Dial-In Activity...") {
                appState.openActivityWindow(of: appState.arapService)
            }
            MenuBarItem("Peers Settings...") {
                appState.openP2PSettingsWindow()
            }
            MenuBarItem("Peers Activity...") {
                appState.openActivityWindow(of: appState.p2pService)
            }
            MenuBarItem("Remote Management Settings...") {
                appState.openRemoteManagementSettingsWindow()
            }
            MenuBarItem("MCP Settings...") {
                appState.openMCPSettingsWindow()
            }
            MenuBarItem("MCP Activity...") {
                appState.openActivityWindow(of: appState.mcpService)
            }
            MenuBarItem("Router Settings...") {
                appState.openRouterSettingsWindow()
            }
            MenuBarItem("Router Activity...") {
                appState.openActivityWindow(of: appState.routerService)
            }
            MenuBarSeparator()
            MenuBarItem("Network Inspector...") {
                appState.openNetworkInspectorWindow()
            }
            MenuBarItem("Packet Monitor...") {
                appState.openPacketMonitorWindow()
            }
            MenuBarItem("Program Linking...") {
                appState.openProgramLinkingWindow()
            }
            MenuBarItem("Script Editor...") {
                appState.openScriptEditorWindow()
            }
            if PlatformCapabilities.supportsPrivilegedHelper {
                MenuBarItem("Helper Monitor...") {
                    appState.openHelperMonitorWindow()
                }
            }
        }
    }

    private var windowMenu: MenuBarMenu {
        MenuBarMenu("Window") {
            #if os(macOS)
            MenuBarItem("Minimize", shortcut: "m") {
                NSApp.keyWindow?.performMiniaturize(nil)
            }
            #endif
            MenuBarItem("Zoom") {
                appState.toggleMainWindowCompactMode()
            }
            if !PlatformCapabilities.isBrowserHosted {
                MenuBarSeparator()
                MenuBarItem("Bring All to Front") {
                    Application.bringAllWindowsToFront()
                }
            }
            MenuBarDynamic {
                let windows = appState.openWindows
                if !windows.isEmpty {
                    MenuBarSeparator()
                }
                for window in windows {
                    MenuBarItem(window.title, id: window.id, isChecked: { appState.focusedWindowID == window.id }) {
                        SetWindowFocus.now(window.id)
                    }
                }
            }
        }
    }

    private func viewModeItem(_ title: String, _ mode: ViewMode) -> MenuBarItem {
        MenuBarItem(title, isEnabled: hasAnyFinderWindow, isChecked: {
            session?.viewMode == mode || appState.focusedDiskImageSession?.viewMode == mode
        }) {
            session?.viewMode = mode
            appState.focusedDiskImageSession?.viewMode = mode
        }
    }

    private func sortItem(_ title: String, _ column: SortColumn, ascending: Bool) -> MenuBarItem {
        MenuBarItem(title, isEnabled: hasAnyFinderWindow, isChecked: {
            session?.sortColumn == column || appState.focusedDiskImageSession?.sortColumn == column
        }) {
            if let session {
                session.sortColumn = column
                session.sortAscending = ascending
                session.resort()
            }
            if let disk = appState.focusedDiskImageSession {
                disk.sortColumn = column
                disk.sortAscending = ascending
                disk.resort()
            }
        }
    }
}

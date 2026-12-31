// AppState+Windows.swift
// AfterTalkGUI
//
// Window focus tracking, Cmd+W closing, window/dialog openers, HFS disk image windows, and error alerts.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState {
    /// The browser window that takes files dropped from the desktop.
    ///
    /// When the window under the pointer is known, only that one counts: files never go to another
    /// server because the window they were dropped on is read-only or shows no folder. A read-only
    /// session is returned as well, and says so itself. The focused window is used only when the
    /// platform cannot tell where the drop was.
    func uploadTarget(forDropOnWindow windowKey: String?) -> BrowserSession? {
        guard let windowKey else { return focusedSession }
        return browserSessions.first { $0.isOpen && "###browser_\($0.id)" == windowKey }
    }

    // MARK: - HFS Disk Image Browsing

    func openDiskImage(volume: HFSVolume, sourceName: String, sourceLocation: String) {
        let session = DiskImageSession(
            volume: volume,
            sourceName: sourceName,
            sourceLocation: sourceLocation
        )
        session.onError = { [weak self] msg in
            self?.showError(title: "Disk Image Error", message: msg)
        }
        diskImageSessions.append(session)
        SetWindowFocus.now("###diskimage_\(session.id)")
    }

    /// Opens the disk image at `url` in a window. The returned task ends when the file is no longer needed.
    @discardableResult
    func openLocalDiskImage(url: URL) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            // Reading a large image takes time, so it does not happen on the main actor.
            let result = await Task.detached { () -> Result<HFSVolume, any Error> in
                Result { try HFSVolume.parse(Data(contentsOf: url, options: .mappedIfSafe)) }
            }.value
            switch result {
            case .success(let volume):
                self?.openDiskImage(volume: volume, sourceName: url.lastPathComponent, sourceLocation: url.deletingLastPathComponent().path)
            case .failure(let error):
                self?.showError(title: "Could Not Open Disk Image \"\(url.lastPathComponent)\"", message: error.localizedDescription)
            }
        }
    }

    func handleClosedDiskImages(_ closed: [DiskImageSession]) {
        for session in closed {
            switch _focusedWindow {
            case .diskImage(let focused) where focused === session,
                 .diskImageContentViewer(let focused) where focused === session,
                 .diskImageResourceViewer(let focused) where focused === session:
                _focusedWindow = nil
            default:
                break
            }
            if activeDrag?.sourceDiskImageSession === session {
                activeDrag = nil
            }
            session.close()
        }
    }

    // MARK: - Focus Tracking (for global menu bar & Cmd+W)

    /// Returns the focused browser session ONLY when a Finder browser window is actually focused.
    /// Prevents Edit/File menu actions (Delete, Paste, Rename) from firing on a background browser
    /// while a Control Panel or Utility window is active.
    var focusedSession: BrowserSession? {
        if case .browser(let s) = _focusedWindow, s.isOpen {
            return s
        }
        return nil
    }

    var focusedDiskImageSession: DiskImageSession? {
        if case .diskImage(let s) = _focusedWindow, s.isOpen {
            return s
        }
        return nil
    }

    /// Returns the focused browser session or the first open browser (for explicit "Use Current Server" actions).
    var activeBrowserSession: BrowserSession? {
        if let s = focusedSession { return s }
        if let s = _focusedSession, s.isOpen { return s }
        return browserSessions.first(where: { $0.isOpen })
    }


    var hasOpenBrowser: Bool {
        browserSessions.contains(where: { $0.isOpen }) || diskImageSessions.contains(where: { $0.isOpen })
    }

    var hasAnyVisibleWindow: Bool {
        showMainWindow || hasOpenBrowser || login.server != nil || volumeSelectState != nil
            || hasAnyUtilityWindowOpen || getInfoWindows.contains(where: \.isOpen)
            || connectionInfoWindows.contains(where: \.isOpen)
    }

    /// Close Finder windows, asking first when that would stop a transfer.
    func requestClose(_ sessions: [BrowserSession]) {
        if let prompt = CloseDuringTransferPrompt(closing: sessions) {
            closeDuringTransferPrompt = prompt
            SetWindowFocus.now(AfterTalkWindowID.closeDuringTransfer)
            return
        }
        for session in sessions { session.isOpen = false }
    }

    /// Whether AfterTalk may quit now. While files are being transferred, this opens the alert and returns
    /// `false`; choosing Quit there quits again and is not asked twice.
    func confirmQuit() -> Bool {
        if isQuitConfirmed {
            isQuitConfirmed = false
            return true
        }
        let open = browserSessions.filter(\.isOpen)
        guard !skipQuitConfirmationForRelaunch,
              let prompt = CloseDuringTransferPrompt(closing: open, isQuitting: true) else { return true }
        closeDuringTransferPrompt = prompt
        Application.activate()
        SetWindowFocus.now(AfterTalkWindowID.closeDuringTransfer)
        return false
    }

    /// Answer the alert opened by `requestClose(_:)` or `confirmQuit()`.
    func answerCloseDuringTransferPrompt(_ close: Bool) {
        guard let prompt = closeDuringTransferPrompt else { return }
        closeDuringTransferPrompt = nil
        if close, prompt.isQuitting {
            isQuitConfirmed = true
            // Not from inside the alert's own frame.
            Task { @MainActor in Application.quit() }
        } else if close {
            for session in prompt.sessions { session.isOpen = false }
        }
    }

    /// Close whichever window is currently focused
    func closeCurrentWindow() {
        switch _focusedWindow {
        case .mainWindow:
            hideMainWindow()
        case .networkMapInspector:
            closeNetworkMapInspector()
        case .customizeToolbar:
            showCustomizeToolbar = false
            _focusedWindow = nil
        case .errorAlert:
            dismissErrorAlert()
            _focusedWindow = nil
        case .cleartextPassword:
            login.answerCleartextPasswordPrompt(false)
            _focusedWindow = nil
        case .closeDuringTransfer:
            answerCloseDuringTransferPrompt(false)
            _focusedWindow = nil
        case .textViewer(let session):
            session.closeContentViewer()
            _focusedWindow = session.isOpen ? .browser(session) : nil
        case .resourceViewer(let session):
            session.closeResourceViewer()
            _focusedWindow = session.isOpen ? .browser(session) : nil
        case .getInfo(let entry):
            entry.isOpen = false
            _focusedGetInfo = nil
            _focusedWindow = nil
        case .connectionInfo(let entry):
            entry.isOpen = false
            _focusedWindow = nil
        case .browser(let session):
            requestClose([session])
        case .diskImage(let session):
            session.isOpen = false
            _focusedWindow = nil
        case .diskImageContentViewer(let session):
            session.closeContentViewer()
            _focusedWindow = session.isOpen ? .diskImage(session) : nil
        case .diskImageResourceViewer(let session):
            session.closeResourceViewer()
            _focusedWindow = session.isOpen ? .diskImage(session) : nil
        case .volumeSelect:
            dismissVolumeSelect()
            _focusedWindow = nil
        case .login:
            login.cancel()
            _focusedWindow = nil
        case .changePassword:
            login.cancelChangePassword()
            _focusedWindow = .login
        case .serverAddress:
            addressDraft.isOpen = false
            addressDraft.error = ""
            _focusedWindow = nil
        case .widgetGallery:
            showWidgetGallery = false
            _focusedWindow = nil
        case .settings:
            showSettings = false
            _focusedWindow = nil
        case .appleShareActivity:
            showAppleShareActivity = false
            _focusedWindow = nil
        case .backupActivity:
            showBackupActivity = false
            _focusedWindow = nil
        case .printers:
            showPrinters = false
            _focusedWindow = nil
        case .laserWriterUtility:
            showLaserWriterUtility = false
            laserWriterUtility.stop()
            _focusedWindow = nil
        case .mountedVolumes:
            showMountedVolumes = false
            _focusedWindow = nil
        case .appleTalkTools:
            showAppleTalkTools = false
            pingService.stop()
            networkInspector.stopAll()
            packetMonitor.stop()
            _focusedWindow = nil
        case .routerActivity:
            showRouterActivity = false
            _focusedWindow = nil
        case .programLinking:
            showProgramLinking = false
            ppcService.stop()
            _focusedWindow = nil
        case .scriptEditor:
            showScriptEditor = false
            scriptEditorService.stop()
            _focusedWindow = nil
        case .helperMonitor:
            showHelperMonitor = false
            helperMonitor.disconnect()
            _focusedWindow = nil
        case .p2pActivity:
            showP2PActivity = false
            _focusedWindow = nil
        case .retroProxyLog:
            showRetroProxyLog = false
            _focusedWindow = nil
        case .timeActivity:
            showTimeActivity = false
            _focusedWindow = nil
        case .netBootActivity:
            showNetBootActivity = false
            _focusedWindow = nil
        case .arapActivity:
            showARAPActivity = false
            _focusedWindow = nil
        case .mcpActivity:
            showMCPActivity = false
            _focusedWindow = nil
        case .mcpAgentInstructions:
            closeMCPAgentInstructions()
        case .anaRemoteScreen(let win):
            anaService.disconnectRemoteWindow(win)
            _focusedWindow = nil
        case .anaTextChat(let win):
            anaService.closeChatWindow(win)
            _focusedWindow = nil
        case .timbuktuRemoteScreen(let win):
            timbuktuService.disconnectRemoteWindow(win)
            _focusedWindow = nil
        case .setupWizard:
            setupWizard.skip(appState: self)
            _focusedWindow = nil
        case .about:
            showAbout = false
            _focusedWindow = nil
        case .updateDialog:
            showUpdateDialog = false
            _focusedWindow = nil
        case nil:
            if let entry = _focusedGetInfo {
                entry.isOpen = false
                _focusedGetInfo = nil
            } else if volumeSelectState != nil {
                dismissVolumeSelect()
            } else if login.server != nil {
                login.cancel()
            } else if showMainWindow {
                hideMainWindow()
            }
        }
    }

    var hasAnyUtilityWindowOpen: Bool {
        showWidgetGallery || showSetupWizard || showAbout || showUpdateDialog || showCustomizeToolbar || showSettings || showAppleShareActivity || showBackupActivity || showPrinters || showLaserWriterUtility
            || networkMapState.isInspectorOpen
            || showMountedVolumes || showAppleTalkTools || showRouterActivity || showP2PActivity
            || showProgramLinking || showScriptEditor || showHelperMonitor || showRetroProxyLog || showTimeActivity
            || showNetBootActivity || showARAPActivity || showMCPActivity || showMCPAgentInstructions
            || anaService.remoteWindows.contains(where: \.isOpen)
            || anaService.chatWindows.contains(where: \.isOpen)
            || timbuktuService.remoteWindows.contains(where: \.isOpen)
    }

    /// Show (or bring to front) the unified AfterTalk main window in its current expanded/compact mode.
    func openMainWindow(
        compact: Bool? = nil,
        viewMode: MainWindowViewMode? = nil,
        preferFinderDestination: Bool = false
    ) {
        preferFinderDestinationOnNextConnect = preferFinderDestination
        if let viewMode {
            setMainWindowViewMode(viewMode)
        }
        showMainWindow = true
        if let compact {
            if isMainWindowCompact != compact {
                setMainWindowCompact(compact)
            } else if !compact {
                ensureChooserDiscoveryActive()
            }
        } else if !isMainWindowCompact {
            ensureChooserDiscoveryActive()
        }
        SetWindowCollapsed.now(AfterTalkWindowID.main, collapsed: false)
        SetWindowFocus.now(AfterTalkWindowID.main)
    }

    /// Ensure Chooser discovery (Bonjour, SLP, AppleTalk NBP, Remote Control) is active.
    func ensureChooserDiscoveryActive() {
        startBonjourDiscovery()
        if links.interfaces.isEmpty {
            refreshInterfaces()
        }
        if !discovery.nbp.isBrowsing {
            startDiscovery()
        }
        if selectedChooserService == .remoteControl
            && (anaService.machines.isEmpty || ppcService.hosts.isEmpty)
            && !isDiscoveringRemoteControl
            && !anaService.isDemoMode
            && !ppcService.isDemoMode {
            refreshRemoteControlHosts()
        }
    }

    /// Hide/close the main AfterTalk window and stop active Chooser discovery.
    func hideMainWindow() {
        discovery.stop()
        showMainWindow = false
        if case .mainWindow = _focusedWindow {
            _focusedWindow = nil
        }
    }

    /// Show (or bring to front) the unified AfterTalk main window expanded to Chooser view.
    func openChooserWindow(preferFinderDestination: Bool = false) {
        openMainWindow(compact: false, viewMode: .chooser, preferFinderDestination: preferFinderDestination)
    }

    /// Show (or bring to front) the unified AfterTalk main window expanded to the live Network Map view.
    func openNetworkMapWindow() {
        openMainWindow(compact: false, viewMode: .map)
    }

    func selectSettingsPane(_ tab: Int32) {
        selectedSettingsTab = tab
        if (tab == 0 || tab == 2 || tab == 3 || tab == 4 || tab == 5 || tab == 12) && links.interfaces.isEmpty {
            refreshInterfaces()
        }
        if tab == 0 || tab == 8 || tab == 12 {
            refreshSerialDevices()
        }
        if tab == 1 {
            fskitService.refreshAll()
        } else if tab == 3 {
            printSharingService.refreshCUPSPrinters()
        } else if tab == 7 {
            netBootService.rescanImages()
        } else if tab == 9 {
            appearance.refreshOmarchyThemeAccent()
            refreshLoginItemState()
        } else if tab == 10 {
            Task { await mcpService.refreshApprovalSnapshot() }
        } else if tab == 12 {
            routerService.ensureDefaultPorts(defaultInterface: links.defaultInterface)
        }
    }

    /// Show (or bring to front) the Classic Mac OS 9 Platinum "About AfterTalk" window.
    func openAboutDialog() {
        showAbout = true
        SetWindowFocus.now(AfterTalkWindowID.about)
    }

    /// Show (or bring to front) the Classic Mac OS 9 Platinum "Software Update" window.
    func openUpdateDialog() {
        #if !AFTERTALK_MAC_APP_STORE
        guard PlatformBridge.supportsSoftwareUpdates && updateService.showsUpdateUI else { return }
        showUpdateDialog = true
        SetWindowFocus.now(AfterTalkWindowID.updateDialog)
        #endif
    }

    func openSettingsWindow(tab: Int32? = nil) {
        if let tab {
            selectSettingsPane(tab)
        } else {
            selectSettingsPane(selectedSettingsTab)
        }
        showSettings = true
        SetWindowFocus.now(AfterTalkWindowID.settings)
    }

    func openAppleTalkSettingsWindow() {
        openSettingsWindow(tab: 0)
    }

    func openFinderIntegrationWindow() {
        openSettingsWindow(tab: 1)
    }

    func openAppleShareSettingsWindow() {
        openSettingsWindow(tab: 2)
    }

    func openPrintingSettingsWindow() {
        openSettingsWindow(tab: 3)
    }

    func openMacIPSettingsWindow() {
        openSettingsWindow(tab: 4)
    }

    func openTimeSettingsWindow() {
        openSettingsWindow(tab: 5)
    }

    func openTimeActivityWindow() {
        showTimeActivity = true
        SetWindowFocus.now(AfterTalkWindowID.timeActivity)
    }

    func openRetroProxySettingsWindow() {
        openSettingsWindow(tab: 6)
    }

    func openRetroProxyLogWindow() {
        showRetroProxyLog = true
        SetWindowFocus.now(AfterTalkWindowID.retroProxyLog)
    }
    func openAppleShareActivityWindow() {
        showAppleShareActivity = true
        SetWindowFocus.now(AfterTalkWindowID.appleShareActivity)
    }

    func openBackupsSettingsWindow() {
        openSettingsWindow(tab: 13)
    }

    func openBackupActivityWindow() {
        showBackupActivity = true
        backupService.refreshFromDisk()
        SetWindowFocus.now(AfterTalkWindowID.backupActivity)
    }

    func openPrintersWindow() {
        if links.interfaces.isEmpty {
            refreshInterfaces()
        }
        showPrinters = true
        SetWindowFocus.now(AfterTalkWindowID.printers)
    }

    func openLaserWriterUtilityWindow(for printer: DiscoveredServer? = nil) {
        if links.interfaces.isEmpty {
            refreshInterfaces()
        }
        if !discovery.nbp.isBrowsing {
            startDiscovery()
        }
        showLaserWriterUtility = true
        if let printer {
            laserWriterUtility.selectPrinter(printer, appState: self)
        } else {
            laserWriterUtility.refreshAll(appState: self)
        }
        SetWindowFocus.now(AfterTalkWindowID.laserWriterUtility)
    }

    func openMacIPLeasesWindow() {
        openAppleTalkToolsWindow(tab: 2)
    }

    func openMountedVolumesWindow() {
        showMountedVolumes = true
        fskitService.refreshMountedVolumes()
        SetWindowFocus.now(AfterTalkWindowID.mountedVolumes)
    }

    func openAppleTalkToolsWindow(tab: Int32? = nil) {
        if links.interfaces.isEmpty { refreshInterfaces() }
        if let tab {
            resolverService.selectedTabIndex = tab
        }
        showAppleTalkTools = true
        SetWindowFocus.now(AfterTalkWindowID.appleTalkTools)
    }

    func openNetworkInspectorWindow() {
        openAppleTalkToolsWindow(tab: 0)
    }

    func openPacketMonitorWindow() {
        openAppleTalkToolsWindow(tab: 5)
    }

    func openRouterSettingsWindow() {
        openSettingsWindow(tab: 12)
    }

    func openRouterActivityWindow(tab: Int32? = nil) {
        if links.interfaces.isEmpty { refreshInterfaces() }
        routerService.ensureDefaultPorts(defaultInterface: links.defaultInterface)
        if let tab {
            routerService.selectedTabIndex = tab
        }
        showRouterActivity = true
        SetWindowFocus.now(AfterTalkWindowID.routerActivity)
    }

    func openHelperMonitorWindow() {
        guard mountLabels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper else { return }
        showHelperMonitor = true
        helperMonitor.connectAndRefresh()
        SetWindowFocus.now(AfterTalkWindowID.helperMonitor)
    }

    func openP2PSettingsWindow(tab: Int32? = nil) {
        if let tab {
            p2pService.selectedPeersTab = tab
        }
        openSettingsWindow(tab: 11)
    }

    func openP2PActivityWindow(tab: Int32? = nil) {
        if let tab {
            p2pService.selectedActivityTab = tab
        }
        showP2PActivity = true
        SetWindowFocus.now(AfterTalkWindowID.p2pActivity)
    }

    func openChooserForP2PPeer(peerID: String, displayName: String) {
        openChooserWindow()
        p2pService.statusFeedback = "Browsing \(displayName) in Chooser."
    }

    /// Open the standalone Server Address window
    func openServerAddressModal() {
        refreshSerialDevices()
        addressDraft.prepare(
            interfaces: links.interfaces,
            defaultInterface: links.defaultInterface,
            serialDevices: links.serialDevices.map(\.path),
            preferredSerialDevice: links.tashTalkDevice
        )
        addressDraft.isOpen = true
        SetWindowFocus.now(AfterTalkWindowID.serverAddress)
    }

    /// Show a persistent Mac OS 9 Stop-sign error alert (queued if another alert is already visible).
    func showError(title: String = "An error occurred.", message: String) {
        let friendly = PlatinumForm.friendlyError(message)
        if showErrorAlert {
            pendingErrorAlerts.append((title: title, message: friendly))
            return
        }
        errorAlertTitle = title
        connectionError = friendly
        showErrorAlert = true
        SetWindowFocus.now("###error_alert")
    }

    /// Remove the error alert when a new attempt starts.
    func clearErrorAlert() {
        connectionError = ""
        showErrorAlert = false
    }

    func dismissErrorAlert() {
        if !pendingErrorAlerts.isEmpty {
            let next = pendingErrorAlerts.removeFirst()
            errorAlertTitle = next.title
            connectionError = next.message
            showErrorAlert = true
            SetWindowFocus.now("###error_alert")
        } else {
            showErrorAlert = false
        }
    }

}

// AfterTalkScene.swift
// AfterTalkGUI
//
// Root cross-platform Platinum scene shared across macOS, Linux, and WebAssembly.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives

// MARK: - Main Scene

/// All windows of the app, drawn once per frame on the Mac, Linux and in the browser.
@MainActor
struct AfterTalkScene: Scene {
    let state: AppState

    func render() {
        // Load system icon textures on first frame (Metal device is ready by now)
        SystemIconTextures.shared.loadAll()

        #if os(WASI)
        WASIVirtualEnvironment.isNetworkMapVisible = state.isNetworkMapVisible
        #endif

        state._focusedGetInfo = nil
        // The services may still need a moment to stop.
        if state.isQuitting { return }
        state.followToolsTunnel()
        state.chatRoomService.noteInput()

        renderAssistantAndAbout()
        renderMainAndSettingsWindows()
        renderToolWindows()
        renderServiceActivityWindows()
        renderRemoteControlWindows()
        renderServerDialogs()
        renderFileWindows()
        renderRemoteDialogs()

        // Global dialogs (shown on top of any screen)
        ServerAddressDialog(state: state).render()
        if state.login.server == nil {
            ConnectingDialog(state: state).render()
        }
        CleartextPasswordAlert(state: state).render()
        CloseDuringTransferAlert(state: state).render()
        ErrorAlertDialog(state: state).render()
    }

    private func renderAssistantAndAbout() {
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
        if PlatformBridge.supportsSoftwareUpdates && state.showUpdateDialog {
            UpdateDialog(appState: state).render()
        }
        #endif
    }

    private func renderMainAndSettingsWindows() {
        // Render Unified Main "AfterTalk" Window (Toolbar Strip + Zoom-collapsible Chooser)
        if state.showMainWindow {
            MainWindowScreen(state: state).render()
            if !state.showMainWindow {
                state.discovery.stop()
            }
        }
        if state.networkMapState.isInspectorOpen {
            NetworkMapInspectorDialog(state: state).render()
        }
        NetworkMapDropDialogs(state: state).render()
        if state.showCustomizeToolbar {
            CustomizeToolbarDialog(appState: state).render()
        }

        // Render unified Settings window
        if state.showSettings {
            SettingsScreen(appState: state).render()
        }
    }

    /// The live monitoring windows of file sharing, printing and AppleTalk, and the tools.
    private func renderToolWindows() {
        if state.showMountedVolumes {
            MountedVolumesScreen(appState: state).render()
        }
        if state.showAppleShareActivity {
            AppleShareActivityScreen(appState: state).render()
        }
        if state.showBackupActivity {
            BackupActivityScreen(appState: state).render()
        }
        if state.showPrinters {
            PrintingActivityScreen(appState: state).render()
        }
        if state.showLaserWriterUtility {
            LaserWriterUtilityScreen(appState: state).render()
            if !state.showLaserWriterUtility {
                state.laserWriterUtility.stop()
            }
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
    }

    private func renderServiceActivityWindows() {
        if state.showRetroProxyLog {
            ProxyActivityScreen(appState: state).render()
        }
        if state.showTimeActivity {
            TimeActivityScreen(appState: state).render()
        }
        if state.showChatActivity {
            ChatActivityScreen(appState: state).render()
        }
        for window in state.chatRoomService.windows where window.isOpen {
            ChatRoomScreen(window: window, appState: state).render()
        }
        for info in state.chatRoomService.infos where info.isOpen {
            ChatInfoScreen(info: info, appState: state).render()
        }
        for transfer in state.chatRoomService.openTransfers {
            ChatTransferScreen(transfer: transfer, appState: state).render()
        }
        state.chatRoomService.removeClosedWindows()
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
    }

    /// Each window that shows or controls another Mac. Closed ones are removed, and their connections ended.
    private func renderRemoteControlWindows() {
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
    }

    private func renderServerDialogs() {
        // Render Login dialog if connecting to a new server
        if let server = state.login.server {
            LoginScreen(state: state, server: server).render()
            if state.login.changePassword.isOpen {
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
    }

    /// Finder, disk image and Get Info windows. Closed ones are removed.
    private func renderFileWindows() {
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
    }

    private func renderRemoteDialogs() {
        // Render Host Switcher, Add Remote Host, Add Admin Key, TOFU Trust Certificate, and Remote Folder Browser modals
        if state.remoteHost.showSwitcher {
            HostSwitcherDialog(appState: state).render()
        }
        if state.remoteHost.showAddHost {
            AddRemoteHostDialog(appState: state).render()
        }
        if state.remoteManagementService.showAddAdminKeyModal {
            AddAdminKeyDialog(appState: state).render()
        }
        if let trustPrompt = state.remoteHost.trustPrompt {
            TrustCertificateDialog(appState: state, prompt: trustPrompt).render()
        }
        if state.remoteHost.folderBrowser.isOpen {
            RemoteFolderBrowserDialog(appState: state).render()
        }

        // Remote windows ask for these too, also while the main window is closed or collapsed.
        if state.anaService.showPasswordModal {
            ANAPasswordDialog(appState: state).render()
        }
        if state.timbuktuService.showAuthModal {
            TimbuktuLoginDialog(appState: state).render()
        }
        if state.timbuktuService.showFlashNoteModal {
            TimbuktuFlashNoteDialog(appState: state).render()
        }
    }
}


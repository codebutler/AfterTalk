// SettingsFinderTab.swift
// AfterTalkGUI
//
// Settings Tab 1: Finder (macOS FSKit extension & Helper), Linux FUSE Mounts, and browser Volumes.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Pane 1: Finder

    @UIBuilder func renderFinderHeader(width: Float) -> Void {
        let mountedText = "\(PlatinumForm.plural(fskit.mountedVolumes.count, "volume")) mounted"
        renderPaneHeader(
            id: "finder",
            icon: SystemIconTextures.shared.finder32,
            title: "Finder Integration",
            subtitle: "\(mountedText), Extension: \(extensionStatusCopy), Helper: \(helperStatusCopy)",
            width: width,
            monitor: SettingsMonitorAction("Mounted Volumes...", tooltip: "Open Mounted Volumes") { [self] in
                appState.openMountedVolumesWindow()
            }
        )
    }

    @UIBuilder func renderFinderBody(width: Float) -> Void {
        let boxInnerWidth = width - 20
        let actionBtnW = max(164, ceil(UI.calcTextSize("Open System Settings...").x + 24))

        PlatinumGroupBox("AfterTalk File System", width: width) { [self] in
            Image(textureID: SystemIconTextures.shared.extension32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(extensionStatusCopy)")
                Caption("Allows AFP volumes to mount natively in macOS Finder.", wrapped: true)
                if let hint = extensionGuidanceCopy {
                    Caption(hint, wrapped: true)
                }
            }

            if fskit.extensionStatus == .disabled {
                Spacing()
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionBtnW)
                BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                    Button("Open System Settings...", size: ImVec2(actionBtnW, 0)) { [self] in
                        fskit.openSystemExtensionSettings()
                    }
                }
            } else if fskit.extensionStatus == .notInstalled && !fskit.isRunningFromApplications {
                Spacing()
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionBtnW)
                BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                    Button("Enable Driver...", size: ImVec2(actionBtnW, 0)) { [self] in
                        appState.enableFinderDriverOrMoveToApplications(fromWizard: false)
                    }
                }
            }
        }

        Spacing()

        PlatinumGroupBox("AfterTalk Helper", width: width) { [self] in
            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(helperStatusCopy)")
                Caption("Provides background network access for Finder mounts and EtherTalk.", wrapped: true)
                if let hint = helperGuidanceCopy {
                    Caption(hint, wrapped: true)
                }
            }

            let showInstallHelperButton: Bool = {
                switch fskit.helperStatus {
                case .notRegistered, .error:
                    return true
                case .notFound:
                    return !fskit.isRunningFromApplications
                case .checking, .enabled, .requiresApproval:
                    return false
                }
            }()
            if showInstallHelperButton {
                Spacing()
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionBtnW)
                BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                    Button("Install Helper", size: ImVec2(actionBtnW, 0)) { [self] in
                        appState.installHelperOrMoveToApplications(fromWizard: false)
                    }
                }
            } else if fskit.helperStatus == .requiresApproval {
                Spacing()
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionBtnW)
                BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                    Button("Open System Settings...", size: ImVec2(actionBtnW, 0)) { [self] in
                        fskit.openSystemExtensionSettings()
                    }
                }
            } else if fskit.helperStatus == .enabled {
                Spacing()
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionBtnW)
                BeginDisabled(!PlatformBridge.supportsPrivilegedHelper) { [self] in
                    Button("Helper Monitor...", size: ImVec2(actionBtnW, 0)) { [self] in
                        appState.openHelperMonitorWindow()
                    }
                }
            }

            if let helperError = fskit.helperErrorMessage, !helperError.isEmpty {
                let alreadyShownInGuidance: Bool = {
                    if case .error = fskit.helperStatus { return true }
                    return false
                }()
                if !alreadyShownInGuidance {
                    Spacing()
                    ErrorText(helperError)
                }
            }
        }

        Spacing()

        renderClassicMacArchivesSection(width: width)
    }

    // MARK: - Pane 1 (Linux): FUSE Mounts

    @UIBuilder func renderLinuxFuseHeader(width: Float) -> Void {
        let mountedText = "\(PlatinumForm.plural(fskit.mountedVolumes.count, "volume")) mounted"
        renderPaneHeader(
            id: "fuse",
            icon: SystemIconTextures.shared.volume32,
            title: "FUSE Mounts",
            subtitle: "\(mountedText), \(fskit.linuxFuseStatus.overallStatusText)",
            width: width,
            monitor: SettingsMonitorAction("Mounted Volumes...", tooltip: "Open Mounted Volumes") { [self] in
                appState.openMountedVolumesWindow()
            }
        )
    }

    @UIBuilder func renderLinuxFuseBody(width: Float) -> Void {
        let boxInnerWidth = width - 20
        let fuseStatus = fskit.linuxFuseStatus
        let statusColX = PlatinumForm.labelColumnX(
            labels: ["/dev/fuse:", "fusermount:", "Mount Folder:"],
            startX: 0,
            gap: 10
        )

        PlatinumGroupBox("Linux FUSE Status", width: width) { [self] in
            Image(textureID: SystemIconTextures.shared.volume32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(fuseStatus.overallStatusText)")
                Caption("Mounts Classic Mac AFP volumes directly into the Linux filesystem via FUSE 3.", wrapped: true)
            }

            let refreshW: Float = 76
            SameLine(offsetFromStartX: boxInnerWidth - refreshW)
            Button("Refresh##fuse_env_refresh", size: ImVec2(refreshW, 0)) { [self] in
                fskit.refreshAll()
            }

            Spacing()

            GenevaScope {
                Text("/dev/fuse:")
                SameLine(offsetFromStartX: statusColX)
                Text(fuseStatus.fuseDeviceStatusText)

                Text("fusermount:")
                SameLine(offsetFromStartX: statusColX)
                Text(fuseStatus.fusermountStatusText)
            }

            if let hint = fuseStatus.guidanceText {
                Spacing()
                Caption(hint, wrapped: true)
            }
        }

        Spacing()

        PlatinumGroupBox("Default Mount Folder", width: width) { [self] in
            let chooseW: Float = 84
            let inputW = max(120, boxInnerWidth - statusColX - chooseW - 8)
            let mountBaseBinding = Binding<String>(
                get: { fskit.linuxMountBaseDirectory },
                set: { fskit.setLinuxMountBaseDirectory($0) }
            )
            Text("Mount Folder:").alignTextToFramePadding()
            SameLine(offsetFromStartX: statusColX)
            SetNextItemWidth(inputW)
            InputText("##fuse_mount_base_dir", text: mountBaseBinding)
            SameLine(spacing: 8)
            Button("Choose...", size: ImVec2(chooseW, 0)) { [self] in
                let fskit = self.fskit
                PlatformBridge.chooseOpenURLsAsync(
                    title: "Choose Default Mount Folder",
                    prompt: "Select Folder",
                    canChooseFiles: false,
                    canChooseDirectories: true,
                    allowsMultipleSelection: false
                ) { urls in
                    if let url = urls.first {
                        fskit.setLinuxMountBaseDirectory(url.path)
                    }
                }
            }
            Spacing()
            Caption("New FUSE mounts are created inside this directory (default: ~/AfterTalk).", wrapped: true)
        }

        Spacing()

        renderClassicMacArchivesSection(width: width)
    }

    // MARK: - Pane 1 (Web): Volumes

    @UIBuilder func renderWebVolumesHeader(width: Float) -> Void {
        renderPaneHeader(
            id: "web_volumes",
            icon: SystemIconTextures.shared.volume32,
            title: "Volumes",
            subtitle: "\(PlatinumForm.plural(fskit.mountedVolumes.count, "volume")) mounted",
            width: width,
            monitor: SettingsMonitorAction("Mounted Volumes...", tooltip: "Open Mounted Volumes") { [self] in
                appState.openMountedVolumesWindow()
            }
        )
    }

    @UIBuilder func renderWebVolumesBody(width: Float) -> Void {
        PlatinumGroupBox("Desktop Volumes", width: width) { [self] in
            Image(textureID: SystemIconTextures.shared.volume32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                if fskit.extensionStatus.isWorking {
                    Text("Status: Available")
                    Caption("Volumes opened with Desktop appear on the desktop of this page and in Terminal under /Volumes.", wrapped: true)
                } else {
                    Text("Status: Not Available")
                    Caption("This page has no desktop to mount volumes on. Open them in AfterTalk instead.", wrapped: true)
                }
            }
        }

        Spacing()

        renderClassicMacArchivesSection(width: width)
    }

    // MARK: - Shared Sections

    @UIBuilder private func renderClassicMacArchivesSection(width: Float) -> Void {
        PlatinumGroupBox("Classic Mac Archives", width: width) { [self] in
            let autoDecodeBinding = Binding<Bool>(
                get: { appState.autoDecodeArchivesOnUpload },
                set: { appState.setAutoDecodeArchivesOnUpload($0) }
            )
            Checkbox("Auto-unpack Classic Mac archives on upload", value: autoDecodeBinding)
            Caption(
                "Peels nested Classic Mac archives (.hqx, .bin, .sit, .img, .dsk, .smi, Mac .zip) locally and writes data forks, resource forks, and 32-byte FinderInfo directly onto the AFP volume.",
                wrapped: true
            )
        }
    }


    private var extensionStatusCopy: String {
        if !PlatformBridge.supportsPrivilegedHelper {
            return "Not Available"
        }
        switch fskit.extensionStatus {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .disabled: return "Disabled"
        case .notInstalled: return "Not Installed"
        case .unavailable: return "Requires macOS 15.4+"
        case .error: return "Unavailable"
        }
    }

    private var extensionGuidanceCopy: String? {
        if !PlatformBridge.supportsPrivilegedHelper {
            return PlatformBridge.isBrowserHosted
                ? "Not available in the browser demo."
                : "Native Finder mounting requires macOS 15.4 or later."
        }
        switch fskit.extensionStatus {
        case .disabled:
            return "Enable AfterTalk in System Settings > Login Items & Extensions."
        case .notInstalled:
            return fskit.isRunningFromApplications
                ? "Reopen AfterTalk from /Applications to finish registering the Finder extension."
                : "Move AfterTalk.app into /Applications to register the Finder extension."
        case .unavailable:
            return "Native Finder mounting requires macOS 15.4 or later."
        case .error(let msg):
            return PlatinumForm.friendlyError(msg)
        case .checking, .enabled:
            return nil
        }
    }

    private var helperStatusCopy: String {
        if !PlatformBridge.supportsPrivilegedHelper {
            return "Not Available"
        }
        switch fskit.helperStatus {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .requiresApproval: return "Approval Required"
        case .notRegistered: return "Disabled"
        case .notFound: return "Not Installed"
        case .error: return "Unavailable"
        }
    }

    private var helperGuidanceCopy: String? {
        if !PlatformBridge.supportsPrivilegedHelper {
            return PlatformBridge.isBrowserHosted
                ? "Not available in the browser demo."
                : "AfterTalk Helper is only available in the macOS desktop app."
        }
        switch fskit.helperStatus {
        case .requiresApproval:
            return "Approve AfterTalk Helper in System Settings > Login Items & Extensions."
        case .notRegistered:
            return "Click Install Helper to register the background service."
        case .notFound:
            return fskit.isRunningFromApplications
                ? "The helper service is missing from this build."
                : "Move AfterTalk.app into /Applications to enable the helper service."
        case .error(let msg):
            if let helperError = fskit.helperErrorMessage, !helperError.isEmpty {
                return helperError
            }
            return PlatinumForm.friendlyError(msg)
        case .checking, .enabled:
            return nil
        }
    }
}

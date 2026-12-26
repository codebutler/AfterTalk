// SettingsFinderTab.swift
// AfterTalkGUI
//
// Settings Tab 1: Finder (macOS FSKit extension & Helper) and Linux FUSE Mounts.

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Tab 1: Finder

    @UIBuilder func renderFinderTab() -> Void {
        let boxInnerWidth = tabInnerWidth - 20

        PlatinumGroupBox("AfterTalk File System", width: tabInnerWidth) { [self] in
            Image(textureID: SystemIconTextures.shared.finder32, size: ImVec2(32, 32))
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
                let settingsW: Float = 164
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - settingsW)
                Button("Open System Settings...", size: ImVec2(settingsW, 0)) { [self] in
                    fskit.openSystemExtensionSettings()
                }
            }
        }

        Spacing()

        PlatinumGroupBox("AfterTalk Helper", width: tabInnerWidth) { [self] in
            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(helperStatusCopy)")
                Caption("Provides background network access for Finder mounts and EtherTalk.", wrapped: true)
                if let hint = helperGuidanceCopy {
                    Caption(hint, wrapped: true)
                }
            }

            if fskit.helperStatus == .notRegistered {
                Spacing()
                let actionW: Float = 132
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionW)
                Button("Enable Helper", size: ImVec2(actionW, 0)) { [self] in
                    fskit.registerHelperDaemon()
                }
            } else if fskit.helperStatus == .requiresApproval {
                Spacing()
                let actionW: Float = 164
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionW)
                Button("Open System Settings...", size: ImVec2(actionW, 0)) { [self] in
                    fskit.openSystemExtensionSettings()
                }
            }
        }

        Spacing()

        PlatinumGroupBox("Classic Mac Archives", width: tabInnerWidth) { [self] in
            let autoDecodeBinding = Binding<Bool>(
                get: { appState.autoDecodeArchivesOnUpload },
                set: { appState.setAutoDecodeArchivesOnUpload($0) }
            )
            Checkbox("Auto-decode MacBinary (.bin) and BinHex (.hqx) on upload", value: autoDecodeBinding)
            Caption(
                "Writes data fork, resource fork, and Classic Mac Type/Creator metadata directly to the AFP server.",
                wrapped: true
            )
        }
    }

    // MARK: - Tab 1 (Linux): FUSE Mounts

    @UIBuilder func renderLinuxFuseTab() -> Void {
        let boxInnerWidth = tabInnerWidth - 20
        let fuseStatus = fskit.linuxFuseStatus
        let statusColX = PlatinumForm.labelColumnX(
            labels: ["/dev/fuse:", "fusermount:", "Mount Folder:"],
            startX: 0,
            gap: 10
        )

        PlatinumGroupBox("Linux FUSE Status", width: tabInnerWidth) { [self] in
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

        PlatinumGroupBox("Default Mount Folder", width: tabInnerWidth) { [self] in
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
                let urls = PlatformBridge.chooseOpenURLs(
                    title: "Choose Default Mount Folder",
                    prompt: "Select Folder",
                    canChooseFiles: false,
                    canChooseDirectories: true,
                    allowsMultipleSelection: false
                )
                if let url = urls.first {
                    fskit.setLinuxMountBaseDirectory(url.path)
                }
            }
            Spacing()
            Caption("New FUSE mounts are created inside this directory (default: ~/AfterTalk).", wrapped: true)
        }

        Spacing()

        PlatinumGroupBox("Active FUSE Mounts", width: tabInnerWidth) { [self] in
            if fskit.mountedVolumes.isEmpty {
                Child("##fuse_active_mounts_empty", size: ImVec2(boxInnerWidth, 92),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                    TextDisabled("No active fuse.aftertalk volumes mounted.")
                    TextDisabled("Connect to a server in Chooser and select File Manager (FUSE) to mount.")
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            } else {
                ListFontScope { [self] in
                    Table(
                        "##fuse_active_mounts_table",
                        columns: 3,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, 110)
                    ) { [self] in
                        TableSetupColumn("Volume", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("Mount Point", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.54)
                        TableSetupColumn("Mode", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 72)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<fskit.mountedVolumes.count) { [self] i in
                            let vol = fskit.mountedVolumes[i]
                            let isSelected = (fskit.selectedMountID == vol.id)
                            let textCol = UI.platinumRowTextColor(selected: isSelected)

                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }

                            TableNextColumn()
                            Image(textureID: SystemIconTextures.shared.volume16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            let selFlags = ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                            let selBinding = Binding<Bool>(
                                get: { isSelected },
                                set: { if $0 { fskit.selectedMountID = vol.id } }
                            )
                            Selectable("\(vol.name)##fuse_mnt_\(i)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .onDoubleClicked { [self] in
                                    fskit.revealInFinder(vol)
                                }
                                .contextMenu { [self] in
                                    let _ = { fskit.selectedMountID = vol.id }()
                                    MenuItem("Open in File Manager") {
                                        fskit.revealInFinder(vol)
                                    }
                                    Separator()
                                    MenuItem("Unmount") {
                                        fskit.unmountVolume(vol)
                                    }
                                }

                            TableNextColumn()
                            Text(vol.mountPoint.path)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .tooltip(vol.sourceURL)

                            TableNextColumn()
                            Text(vol.isReadOnly ? "Read-Only" : "Read/Write")
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
                }
            }

            Spacing()

            let selected = fskit.selectedMountEntry
            BeginDisabled(selected == nil) { [self] in
                Button("Open", size: ImVec2(76, 0)) {
                    if let entry = selected { fskit.revealInFinder(entry) }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(selected == nil) { [self] in
                Button("Unmount", size: ImVec2(84, 0)) {
                    if let entry = selected { fskit.unmountVolume(entry) }
                }
            }
            let listRefreshW: Float = 76
            SameLine(offsetFromStartX: boxInnerWidth - listRefreshW)
            Button("Refresh##fuse_mounts_refresh", size: ImVec2(listRefreshW, 0)) { [self] in
                fskit.refreshMountedVolumes()
            }

            if !fskit.errorMessage.isEmpty {
                Spacing()
                Text(fskit.errorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            } else if !fskit.statusMessage.isEmpty {
                Spacing()
                Caption(fskit.statusMessage, wrapped: true)
            }
        }

        Spacing()

        PlatinumGroupBox("Classic Mac Archives", width: tabInnerWidth) { [self] in
            let autoDecodeBinding = Binding<Bool>(
                get: { appState.autoDecodeArchivesOnUpload },
                set: { appState.setAutoDecodeArchivesOnUpload($0) }
            )
            Checkbox("Auto-decode MacBinary (.bin) and BinHex (.hqx) on upload", value: autoDecodeBinding)
            Caption(
                "Writes data fork, resource fork, and Classic Mac Type/Creator metadata directly to the AFP server.",
                wrapped: true
            )
        }
    }


    private var extensionStatusCopy: String {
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
        switch fskit.extensionStatus {
        case .disabled:
            return "Enable AfterTalk in System Settings → Login Items & Extensions."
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
        switch fskit.helperStatus {
        case .requiresApproval:
            return "Approve AfterTalk Helper in System Settings → Login Items & Extensions."
        case .notRegistered:
            return "Click Enable Helper to register the background service."
        case .notFound:
            return fskit.isRunningFromApplications
                ? "The helper service is missing from this build."
                : "Move AfterTalk.app into /Applications to enable the helper service."
        case .error(let msg):
            return PlatinumForm.friendlyError(msg)
        case .checking, .enabled:
            return nil
        }
    }
}

// MountedVolumesScreen.swift
// AfterTalkGUI
//
// Manages AFP volumes currently mounted natively in macOS Finder via the
// AfterTalkFS FSKit extension, styled with an AppleShare IP–style multi-column
// Platinum table in Geneva. Updates automatically via NSWorkspace mount/unmount
// notifications and tracks selection by stable volume ID.

import Foundation
import CImGui
import SwiftImGui
import AfterTalkClient

@MainActor
struct MountedVolumesScreen: Screen {
    let appState: AppState

    private var fskit: FSKitMountService { appState.fskitService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        Window("Mounted Volumes\(AfterTalkWindowID.mountedVolumes)",
               open: appState.$showMountedVolumes,
               size: ImVec2(520, 310),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(440, 240),
               maxSize: ImVec2(1200, 900),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .mountedVolumes }

            let labels = appState.mountLabels
            // Browser pages without a desktop have nowhere to mount (same rule as Select Volume).
            let canOfferMount = appState.mountUIPlatform != .web || fskit.extensionStatus.isWorking
            ContentRegion { avail in
                let originX = UI.cursorPos.x
                let countStr = "\(PlatinumForm.plural(fskit.mountedVolumes.count, "Volume"))."
                Text(labels.mountedVolumesHeader)
                SameLine(spacing: 0)
                GenevaScope {
                    let textW = UI.calcTextSize(countStr).x
                    SetCursorPosX(max(originX + 220, originX + avail.x - textW))
                    Text(countStr)
                }
            }
            Spacing()

            let showStatusRow = !fskit.errorMessage.isEmpty || !fskit.statusMessage.isEmpty
            let bottomReserve: Float = DialogButtonBar.reservedHeight(hasDefaultButton: false) + (showStatusRow ? 22 : 0)

            if fskit.mountedVolumes.isEmpty {
                Child("##mounted_volumes_empty", size: ImVec2(-1, -bottomReserve),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                    TextDisabled("No AfterTalk volumes are currently mounted.")
                    TextDisabled(canOfferMount ? labels.mountedVolumesEmptyHint : labels.mountUnavailableAlertMessage)
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            } else {
                ListFontScope { [self] in
                    Table(
                        "##mounted_volumes_table",
                        columns: 4,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(-1, -bottomReserve)
                    ) { [self] in
                        TableSetupColumn("Volume", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                        TableSetupColumn("Server", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("Available", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                        TableSetupColumn("Capacity", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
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
                            let roSuffix = vol.isReadOnly ? " (Read-Only)" : ""
                            let selFlags = ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                            let selBinding = Binding<Bool>(
                                get: { isSelected },
                                set: { if $0 { fskit.selectedMountID = vol.id } }
                            )
                            Selectable("\(vol.name)\(roSuffix)##mv_\(i)", selected: selBinding, flags: selFlags)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                .onDoubleClicked { [self] in
                                    fskit.revealInFinder(vol)
                                }
                                .contextMenu { [self] in
                                    let _ = { fskit.selectedMountID = vol.id }()
                                    MenuItem(labels.mountedVolumesOpenMenuItem) {
                                        fskit.revealInFinder(vol)
                                    }
                                    Separator()
                                    MenuItem(labels.mountedVolumesUnmountAction) {
                                        fskit.unmountVolume(vol)
                                    }
                                }

                            TableNextColumn()
                            Text(vol.serverHost).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            let freeStr = vol.totalBytes > 0 ? Formatters.formatSize(Int64(clamping: vol.freeBytes)) : "—"
                            rightAlignedCellText(freeStr, color: textCol)

                            TableNextColumn()
                            let totalStr = vol.totalBytes > 0 ? Formatters.formatSize(Int64(clamping: vol.totalBytes)) : "—"
                            rightAlignedCellText(totalStr, color: textCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }
            }

            if showStatusRow {
                Spacing()
                if !fskit.errorMessage.isEmpty {
                    Text(fskit.errorMessage)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                } else {
                    Caption(fskit.statusMessage)
                }
            }

            let selected = fskit.selectedMountEntry
            DialogButtonBar(
                leading: [
                    DialogButton("Mount...", minWidth: 88, enabled: canOfferMount) { [self] in
                        appState.openChooserWindow(preferFinderDestination: true)
                    }
                ],
                trailing: [
                    DialogButton("Open", minWidth: 76, enabled: selected != nil) {
                        if let entry = selected { fskit.revealInFinder(entry) }
                    },
                    DialogButton(labels.mountedVolumesUnmountAction, minWidth: 80, enabled: selected != nil) {
                        if let entry = selected { fskit.unmountVolume(entry) }
                    }
                ]
            )
        }
    }

    @UIBuilder private func rightAlignedCellText(_ text: String, color: ImVec4) -> Void {
        ContentRegion { avail in
            let w = UI.calcTextSize(text).x
            if avail.x > w {
                SetCursorPosX(UI.cursorPos.x + (avail.x - w))
            }
            Text(text).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), color)
        }
    }
}

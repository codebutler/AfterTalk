// RemoteFolderBrowserDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum modal titled `Choose Folder on <Host>` used when
// picking folders on a remote AfterTalk daemon host (e.g., adding an AFP share
// or NetBoot image directory on a headless Raspberry Pi). Visually distinct
// from local OS file pickers so remote and local paths are never confused.
//
// Follows clean Classic Mac OS 8.5/9 Navigation Services (`NavChooseFolder`) semantics:
// - When a subfolder row is highlighted, the bottom-right primary default button
//   becomes `Open` (clicking it or pressing Return navigates inside and clears row
//   selection).
// - When no subfolder row is selected (including after clicking empty space below
//   the rows or pressing `Up`), the primary default button is `Choose` (choosing
//   the currently browsed folder).

import Foundation
import SwiftImGui
import CImGui
import AfterTalkDaemon

/// Chooses a folder on the computer that the app manages over the network.
@MainActor
struct RemoteFolderBrowserDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 528

    @UIBuilder var body: Void {
        let browser = appState.remoteHost.folderBrowser
        let hostTitle = browser.hostName.isEmpty ? "Remote Host" : browser.hostName
        let title = "Choose Folder on \(hostTitle)\(AfterTalkWindowID.remoteFolderBrowser)"

        Window(
            title,
            style: .dialog,
            open: browser.$isOpen,
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900)
        ) { [self] in
            let selectedSubfolder: RemoteHostDirectoryEntry? = {
                guard let entry = browser.selectedEntry, entry.isDirectory else { return nil }
                return entry
            }()

            OnWindowFocused {
                appState._focusedWindow = .dialog(id: AfterTalkWindowID.remoteFolderBrowser) { browser.isOpen = false }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) {
                browser.isOpen = false
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                if let folder = selectedSubfolder {
                    openSubfolder(folder)
                } else {
                    chooseCurrentFolder()
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                if let folder = selectedSubfolder {
                    openSubfolder(folder)
                } else {
                    chooseCurrentFolder()
                }
            }

            let innerW = UI.contentRegionAvail.x

            // Top path bar with Up button and current remote path
            let upBtnW: Float = 54
            BeginDisabled(browser.parentPath == nil || browser.isLoading) {
                Button("Up", size: ImVec2(upBtnW, 0)) { [self] in
                    if let parent = browser.parentPath {
                        browser.selectedIndex = -1
                        appState.remoteHost.refreshFolderListing(path: parent)
                    }
                }
            }
            SameLine(spacing: 8)
            SetNextItemWidth(max(180, innerW - upBtnW - 8))
            let pathBinding = Binding<String>(get: { browser.currentPath }, set: { _ in })
            InputText(
                "##remote_browser_path",
                text: pathBinding,
                flags: ImGuiInputTextFlags(ImGuiInputTextFlags_ReadOnly.rawValue)
            )

            Spacing()

            // Classic Platinum multi-column Geneva folder list
            let tableH: Float = 264
            let folderIcon = SystemIconTextures.shared.folder16
            let docIcon = SystemIconTextures.shared.document16

            ListTable(
                "##remote_browser_entries",
                columns: 3,
                size: ImVec2(innerW, tableH)
            ) {
                TableSetupColumn("Name", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.64)
                TableSetupColumn("Kind", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                TableSetupColumn("Access", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 88)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if browser.isLoading {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("Loading folders from \(hostTitle)...")
                    TableNextColumn()
                    TableNextColumn()
                } else if browser.entries.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("This folder is empty.")
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<browser.entries.count) { i in
                        let entry = browser.entries[i]
                        let isSelected = (browser.selectedIndex == Int32(i))
                        let rowCol = UI.platinumRowTextColor(selected: isSelected)
                        ListTableRow(selected: isSelected)
                        TableNextColumn()
                        Image(textureID: entry.isDirectory ? folderIcon : docIcon, size: ImVec2(14, 14))
                        SameLine(spacing: 6)
                        Selectable(
                            "\(entry.name)##rb_entry_\(i)",
                            selected: .constant(isSelected),
                            flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue | ImGuiSelectableFlags_AllowDoubleClick.rawValue)
                        ) {
                            browser.selectedIndex = Int32(i)
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                        .onDoubleClicked { [self] in
                            if entry.isDirectory {
                                openSubfolder(entry)
                            }
                        }
                        TableNextColumn()
                        Text(entry.isDirectory ? "Folder" : "File").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                        TableNextColumn()
                        Text(entry.isWritable ? "Read, Write" : "Read-only").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                    }
                    if browser.omittedEntries > 0 {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("\(browser.omittedEntries) more items are not shown.")
                        TableNextColumn()
                        TableNextColumn()
                    }
                }

                // Clicking empty space below the rows clears selection so `Choose` selects the current folder.
                if UI.isWindowHovered()
                    && UI.isMouseClicked(ImGuiMouseButton(ImGuiMouseButton_Left.rawValue))
                    && !UI.isAnyItemHovered {
                    let _ = { browser.selectedIndex = -1 }()
                }
            }

            if !browser.errorMessage.isEmpty {
                Spacing()
                ErrorText(browser.errorMessage)
            }

            // The default button opens the selected folder, or chooses the one shown.
            DialogButtonBar(
                leading: [
                    DialogButton("Refresh", minWidth: 80, enabled: !browser.isLoading) { [self] in
                        appState.remoteHost.refreshFolderListing(path: browser.currentPath)
                    },
                ],
                trailing: [
                    DialogButton("Cancel", minWidth: 80) {
                        browser.isOpen = false
                    },
                    selectedSubfolder.map { folder in
                        DialogButton("Open", minWidth: 96, enabled: !browser.isLoading, isDefault: true) { [self] in
                            openSubfolder(folder)
                        }
                    } ?? DialogButton("Choose", minWidth: 96, enabled: !browser.isLoading, isDefault: true) { [self] in
                        chooseCurrentFolder()
                    },
                ],
                width: innerW
            )
        }
    }

    private func openSubfolder(_ folder: RemoteHostDirectoryEntry) {
        appState.remoteHost.folderBrowser.selectedIndex = -1
        appState.remoteHost.refreshFolderListing(path: folder.fullPath)
    }

    private func chooseCurrentFolder() {
        let browser = appState.remoteHost.folderBrowser
        let chosen = browser.currentPath
        let callback = browser.onChoose
        browser.isOpen = false
        callback?(chosen)
    }
}

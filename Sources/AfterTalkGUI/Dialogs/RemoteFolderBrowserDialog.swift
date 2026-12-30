// RemoteFolderBrowserDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum modal titled `Choose Folder on <Host>` used when
// picking folders on a remote AfterTalk daemon host (e.g., adding an AFP share
// or NetBoot image directory on a headless Raspberry Pi). Visually distinct
// from local OS file pickers so remote and local paths are never confused.
//
// Follows Classic Mac OS 8.5/9 Navigation Services (`NavChooseFolder`) semantics:
// - When a subfolder row is highlighted, the primary default button becomes
//   `Open` (clicking it or pressing Return navigates inside and clears row
//   selection), while a leading `Choose "<current>"` button remains available
//   to pick the currently browsed folder directly.
// - When no subfolder row is selected, the primary default button is `Choose`
//   (choosing the currently browsed folder).

import Foundation
import SwiftImGui
import CImGui
import AfterTalkDaemon

@MainActor
struct RemoteFolderBrowserDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 520
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let browser = appState.remoteFolderBrowser
        let hostTitle = browser.hostName.isEmpty ? "Remote Host" : browser.hostName
        let title = "Choose Folder on \(hostTitle)\(AfterTalkWindowID.remoteFolderBrowser)"

        Window(
            title,
            open: browser.$isOpen,
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900),
            flags: windowFlags
        ) { [self] in
            let selectedSubfolder: RemoteHostDirectoryEntry? = {
                guard let entry = browser.selectedEntry, entry.isDirectory else { return nil }
                return entry
            }()

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) {
                browser.isOpen = false
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if let folder = selectedSubfolder {
                    openSubfolder(folder)
                } else {
                    chooseCurrentFolder()
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if let folder = selectedSubfolder {
                    openSubfolder(folder)
                } else {
                    chooseCurrentFolder()
                }
            }

            let innerW = dialogWidth - 28

            // Top path bar with Up button and current remote path
            let upBtnW: Float = 54
            let refreshBtnW: Float = 72
            BeginDisabled(browser.parentPath == nil || browser.isLoading) {
                Button("Up", size: ImVec2(upBtnW, 0)) { [self] in
                    if let parent = browser.parentPath {
                        browser.selectedIndex = -1
                        appState.refreshRemoteFolderListing(path: parent)
                    }
                }
            }
            SameLine(spacing: 8)
            SetNextItemWidth(max(180, innerW - upBtnW - refreshBtnW - 16))
            let pathBinding = Binding<String>(get: { browser.currentPath }, set: { _ in })
            InputText(
                "##remote_browser_path",
                text: pathBinding,
                flags: ImGuiInputTextFlags(ImGuiInputTextFlags_ReadOnly.rawValue)
            )
            SameLine(spacing: 8)
            BeginDisabled(browser.isLoading) {
                Button("Refresh", size: ImVec2(refreshBtnW, 0)) { [self] in
                    appState.refreshRemoteFolderListing(path: browser.currentPath)
                }
            }

            Spacing()

            // Classic Platinum multi-column Geneva folder list
            let tableH: Float = 264
            let folderIcon = SystemIconTextures.shared.folder16
            let docIcon = SystemIconTextures.shared.document16

            ListFontScope {
                Table(
                    "##remote_browser_entries",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(innerW, tableH)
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
                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }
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
                            Text(entry.isWritable ? "Read, Write" : "Read-Only").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                        }
                    }
                }
            }

            if !browser.errorMessage.isEmpty {
                Spacing()
                Text(browser.errorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()

            // Classic Mac Navigation Services button bar:
            // - Subfolder selected: leading `Choose "<current>"` + trailing `Cancel` & default `Open`
            // - No subfolder selected: trailing `Cancel` & default `Choose`
            if let folder = selectedSubfolder {
                let currentFolderLabel = Self.chooseCurrentLabel(for: browser.currentPath)
                DialogButtonBar(
                    leading: [
                        DialogButton(currentFolderLabel, minWidth: 112, enabled: !browser.isLoading) { [self] in
                            chooseCurrentFolder()
                        },
                    ],
                    trailing: [
                        DialogButton("Cancel", minWidth: 80) {
                            browser.isOpen = false
                        },
                        DialogButton("Open", minWidth: 88, enabled: !browser.isLoading, isDefault: true) { [self] in
                            openSubfolder(folder)
                        },
                    ],
                    width: innerW
                )
            } else {
                DialogButtonBar(
                    trailing: [
                        DialogButton("Cancel", minWidth: 80) {
                            browser.isOpen = false
                        },
                        DialogButton("Choose", minWidth: 96, enabled: !browser.isLoading, isDefault: true) { [self] in
                            chooseCurrentFolder()
                        },
                    ],
                    width: innerW
                )
            }
        }
    }

    private func openSubfolder(_ folder: RemoteHostDirectoryEntry) {
        appState.remoteFolderBrowser.selectedIndex = -1
        appState.refreshRemoteFolderListing(path: folder.fullPath)
    }

    private func chooseCurrentFolder() {
        let browser = appState.remoteFolderBrowser
        let chosen = browser.currentPath
        let callback = browser.onChoose
        browser.isOpen = false
        callback?(chosen)
    }

    private static func chooseCurrentLabel(for path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else {
            return "Choose \"/\""
        }
        let name = (trimmed as NSString).lastPathComponent
        guard !name.isEmpty else { return "Choose \"/\"" }
        if name.count > 18 {
            return "Choose \"\(name.prefix(17))…\""
        }
        return "Choose \"\(name)\""
    }
}

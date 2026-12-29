// NetworkMapDropDialogs.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum modal/floating dialogs triggered by Network Map
// drag-and-drop actions:
// - Pre-targeted Print dialog when dropping a printable file onto a printer node
// - Destination Volume Picker when dropping onto an AFP Mac with multiple open volumes
// - Disk Image drop dialog when File Sharing is active (Open in Browser vs Share via AppleShare)
// - Classic Archive Inspector modal for `.sit` / `.hqx` / `.bin` dropped onto the Hub
//
// Strictly declarative SwiftImGui & authentic Mac OS 8/9 Platinum HIG (zero direct `ImGui.` calls).

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import ClassicMacArchives

@MainActor
struct NetworkMapDropDialogs: Screen {
    let state: AppState

    private let fixedDialogFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        renderPrintDropDialog()
        renderVolumePickerDialog()
        renderDiskImageDropDialog()
        renderArchiveDropDialog()
    }

    // MARK: - 1. Pre-Targeted Classic Print Dialog

    @UIBuilder private func renderPrintDropDialog() -> Void {
        if let pending = state.networkMapState.pendingPrintDrop {
            let openBinding = Binding<Bool>(
                get: { pending.isOpen },
                set: { newVal in
                    pending.isOpen = newVal
                    if !newVal {
                        state.cancelPendingNetworkMapPrint()
                    }
                }
            )
            Window(
                "Print\(AfterTalkWindowID.networkMapPrintDrop)",
                open: openBinding,
                isModal: true,
                flags: fixedDialogFlags
            ) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) {
                    state.cancelPendingNetworkMapPrint()
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), allowInTextInput: true) {
                    state.confirmPendingNetworkMapPrint()
                }

                let contentW: Float = 380
                let printerIcon: ImTextureID = {
                    if NetworkMapSnapshot.isImageWriterNBPType(pending.printer.type),
                       SystemIconTextures.shared.imageWriter32 != ImTextureID_Invalid {
                        return SystemIconTextures.shared.imageWriter32
                    }
                    return SystemIconTextures.shared.laserWriter32
                }()

                Image(textureID: printerIcon, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    Text("Print to \"\(pending.nodeTitle)\"")
                    Caption("\(pending.printer.type) · \(pending.printer.network).\(pending.printer.node)")
                }

                Spacing()

                PlatinumGroupBox("Document", width: contentW) {
                    let labelCol: Float = 76
                    Text("File:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelCol)
                    Text(pending.displayFileName)

                    if pending.fileSizeBytes > 0 {
                        Text("Size:").alignTextToFramePadding()
                        SameLine(offsetFromStartX: labelCol)
                        Text(Formatters.formatSize(pending.fileSizeBytes))
                    }
                }

                Spacing()

                let cancelW: Float = 82
                let printW: Float = 82
                SetCursorPosX(PlatinumForm.windowPadX + contentW - cancelW - printW - 8)
                Button("Cancel", size: ImVec2(cancelW, 0)) {
                    state.cancelPendingNetworkMapPrint()
                }
                SameLine(spacing: 8)
                Button("Print", size: ImVec2(printW, 0)) {
                    state.confirmPendingNetworkMapPrint()
                }
                .isDefault(true)
            }
        }
    }

    // MARK: - 2. Multi-Volume Destination Picker Dialog

    @UIBuilder private func renderVolumePickerDialog() -> Void {
        if let picker = state.networkMapState.pendingVolumePicker {
            let openBinding = Binding<Bool>(
                get: { picker.isOpen },
                set: { newVal in
                    picker.isOpen = newVal
                    if !newVal {
                        state.networkMapState.pendingVolumePicker = nil
                    }
                }
            )
            Window(
                "Select Destination Volume\(AfterTalkWindowID.networkMapVolumePicker)",
                open: openBinding,
                isModal: true,
                flags: fixedDialogFlags
            ) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) {
                    state.networkMapState.pendingVolumePicker = nil
                }

                let contentW: Float = 360
                Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    Text("Upload to \"\(picker.serverName)\"")
                    Caption("Choose which open volume should receive the dropped items:")
                }

                Spacing()

                Child(
                    "##nm_drop_vol_list",
                    size: ImVec2(contentW, 132),
                    childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                ) {
                    SelectableList(count: picker.candidateSessions.count, selection: picker.$selectedIndex) { i in
                        let sess = picker.candidateSessions[i]
                        let subtitle = sess.windowTitle == sess.volumeName
                            ? sess.volumeName
                            : "\(sess.volumeName) — \(sess.windowTitle)"
                        Text(subtitle)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)

                Spacing()

                let cancelW: Float = 82
                let uploadW: Float = 88
                SetCursorPosX(PlatinumForm.windowPadX + contentW - cancelW - uploadW - 8)
                Button("Cancel", size: ImVec2(cancelW, 0)) {
                    state.networkMapState.pendingVolumePicker = nil
                }
                SameLine(spacing: 8)
                Button("Upload", size: ImVec2(uploadW, 0)) {
                    let idx = Int(picker.selectedIndex)
                    let target = (idx >= 0 && idx < picker.candidateSessions.count)
                        ? picker.candidateSessions[idx]
                        : picker.candidateSessions.first
                    let urls = picker.externalURLs
                    let payload = picker.inAppPayload
                    state.networkMapState.pendingVolumePicker = nil
                    if let target {
                        state.deliverDrop(externalURLs: urls, inAppPayload: payload, into: target)
                    }
                }
                .isDefault(true)
            }
        }
    }

    // MARK: - 3. Hub Disk Image Drop Dialog (when File Sharing is Running)

    @UIBuilder private func renderDiskImageDropDialog() -> Void {
        if let pending = state.networkMapState.pendingDiskImageDrop {
            let openBinding = Binding<Bool>(
                get: { pending.isOpen },
                set: { newVal in
                    pending.isOpen = newVal
                    if !newVal {
                        state.networkMapState.pendingDiskImageDrop = nil
                    }
                }
            )
            Window(
                "Open Disk Image\(AfterTalkWindowID.networkMapDiskImageDrop)",
                open: openBinding,
                isModal: true,
                flags: fixedDialogFlags
            ) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) {
                    state.networkMapState.pendingDiskImageDrop = nil
                }

                let contentW: Float = 410
                let label = pending.urls.count == 1
                    ? pending.urls[0].lastPathComponent
                    : "\(pending.urls.count) disk images"

                Image(textureID: SystemIconTextures.shared.volume32, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    Text(label)
                    Caption("Browse locally in AfterTalk or share as a read-only AppleShare volume.")
                }

                Spacing()

                let cancelW: Float = 78
                let shareW: Float = 148
                let openW: Float = 118
                let totalW = cancelW + shareW + openW + 16
                SetCursorPosX(PlatinumForm.windowPadX + max(0, contentW - totalW))
                Button("Cancel", size: ImVec2(cancelW, 0)) {
                    state.networkMapState.pendingDiskImageDrop = nil
                }
                SameLine(spacing: 8)
                Button("Share via AppleShare", size: ImVec2(shareW, 0)) {
                    let urls = pending.urls
                    state.networkMapState.pendingDiskImageDrop = nil
                    for url in urls {
                        _ = state.fileSharingService.addDiskImage(url: url)
                    }
                    state.networkMapState.blinkLED(nodeID: NetworkMapSnapshot.hubNodeID, mode: .tx)
                }
                SameLine(spacing: 8)
                Button("Open in Browser", size: ImVec2(openW, 0)) {
                    let urls = pending.urls
                    state.networkMapState.pendingDiskImageDrop = nil
                    for url in urls {
                        state.openLocalDiskImage(url: url)
                    }
                }
                .isDefault(true)
            }
        }
    }

    // MARK: - 4. Hub Classic Archive Inspector Modal

    @UIBuilder private func renderArchiveDropDialog() -> Void {
        if let pending = state.networkMapState.pendingArchiveDrop {
            let openBinding = Binding<Bool>(
                get: { pending.isOpen },
                set: { newVal in
                    pending.isOpen = newVal
                    if !newVal {
                        state.networkMapState.pendingArchiveDrop = nil
                    }
                }
            )
            Window(
                "\(pending.archiveName) — Archive\(AfterTalkWindowID.networkMapArchiveDrop)",
                open: openBinding,
                isModal: true,
                flags: fixedDialogFlags
            ) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) {
                    state.networkMapState.pendingArchiveDrop = nil
                }

                let contentW: Float = 470
                let countText = pending.entries.count == 1 ? "1 item" : "\(pending.entries.count) items"

                Image(textureID: SystemIconTextures.shared.document32, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    Text(pending.archiveName)
                    Caption("\(pending.formatLabel) · \(countText)")
                }

                Spacing()

                let tableFlags = ImGuiTableFlags(
                    ImGuiTableFlags_BordersOuter.rawValue |
                    ImGuiTableFlags_BordersInnerV.rawValue |
                    ImGuiTableFlags_RowBg.rawValue |
                    ImGuiTableFlags_ScrollY.rawValue |
                    ImGuiTableFlags_SizingStretchProp.rawValue
                )
                ListFontScope {
                    Table("##nm_archive_entries", columns: 3, flags: tableFlags, outerSize: ImVec2(contentW, 180)) {
                        TableSetupColumn("Name", initWidthOrWeight: 0.54)
                        TableSetupColumn("Type / Creator", initWidthOrWeight: 0.24)
                        TableSetupColumn("Size", initWidthOrWeight: 0.22)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        ForEachIndex(0..<pending.entries.count) { i in
                            let row = pending.entries[i]
                            TableNextRow()
                            TableNextColumn()
                            Text(row.isDirectory ? "\(row.name)/" : row.name)
                            TableNextColumn()
                            let tc = row.isDirectory ? "Folder" : "\(row.fileType) / \(row.creator)"
                            Text(tc)
                            TableNextColumn()
                            let total = row.dataSize + row.resourceSize
                            Text(row.isDirectory ? "—" : Formatters.formatSize(total))
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()

                let extractW: Float = 132
                let closeW: Float = 82
                SetCursorPosX(PlatinumForm.windowPadX + contentW - extractW - closeW - 8)
                Button("Extract to Disk...", size: ImVec2(extractW, 0)) { [self] in
                    extractPendingArchive(pending)
                }
                SameLine(spacing: 8)
                Button("Close", size: ImVec2(closeW, 0)) {
                    state.networkMapState.pendingArchiveDrop = nil
                }
                .isDefault(true)
            }
        }
    }

    private func extractPendingArchive(_ pending: NetworkMapPendingArchiveDrop) {
        let data = pending.rawArchiveData
        let format = pending.archiveFormat
        let archiveName = pending.archiveName
        PlatformBridge.chooseExportDirectoryAsync(
            title: "Extract \(archiveName)",
            prompt: "Extract Here"
        ) { [weak state] dirURL in
            guard let dirURL else { return }
            Task.detached(priority: .userInitiated) {
                do {
                    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                    if format == .stuffIt || StuffItArchive.isStuffIt(data) {
                        let archive = try StuffItArchive.parse(data)
                        for entry in archive.entries where !entry.isDirectory {
                            let decoded = try archive.extract(entry)
                            let safeName = decoded.filename.isEmpty ? entry.name : decoded.filename
                            let outURL = dirURL.appendingPathComponent(safeName)
                            try decoded.dataFork.write(to: outURL)
                        }
                    } else if format == .binHex || BinHex4.isBinHex(data) {
                        let file = try BinHex4.decode(data)
                        let outURL = dirURL.appendingPathComponent(file.filename.isEmpty ? "DecodedFile" : file.filename)
                        try file.dataFork.write(to: outURL)
                    } else if format == .macBinary || MacBinary.detectVersion(data) != nil {
                        let file = try MacBinary.decode(data)
                        let outURL = dirURL.appendingPathComponent(file.filename.isEmpty ? "DecodedFile" : file.filename)
                        try file.dataFork.write(to: outURL)
                    }
                    await MainActor.run {
                        state?.networkMapState.pendingArchiveDrop = nil
                    }
                } catch {
                    await MainActor.run {
                        state?.showError(
                            title: "Could Not Extract \"\(archiveName)\"",
                            message: PlatinumForm.friendlyError(error)
                        )
                    }
                }
            }
        }
    }
}

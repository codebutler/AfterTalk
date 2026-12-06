// GetInfoDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui
import AFPProtocol

/// State for a single open Get Info window.
@MainActor
final class GetInfoEntry {
    nonisolated let id: UInt32
    var item: AFPFileInfo
    let session: BrowserSession
    @State var isOpen: Bool = true
    @State var editName: String
    @State var editType: String
    @State var editCreator: String

    init(item: AFPFileInfo, session: BrowserSession) {
        self.id = item.nodeID
        self.item = item
        self.session = session
        self.editName = item.name
        self.editType = item.finderInfo?.fileType.stringValue ?? ""
        self.editCreator = item.finderInfo?.creator.stringValue ?? ""
    }
}

@MainActor
struct GetInfoDialog: Screen {
    let entry: GetInfoEntry
    var appState: AppState?

    /// Label column width for right-aligned bold labels.
    private let labelCol: Float = 80

    @UIBuilder var body: Void {
        let item = entry.item
        SetNextWindowContentSize(ImVec2(280, 0))
        Window("\(item.name) Info###getinfo_\(entry.id)", open: entry.$isOpen, flags: ImGuiWindowFlags(
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
            | ImGuiWindowFlags_NoScrollbar.rawValue
            | ImGuiWindowFlags_NoResize.rawValue
        )) { [self] in
            // Track focus for Cmd+W
            OnWindowFocused { [self] in appState?._focusedGetInfo = entry }

            // Fill content area with Platinum dialog gray (#CCCCCC)
            // over the CDEF's default white content fill.
            DrawList(.window) { dl in
                let winPos = UI.windowPos
                let winSize = UI.windowSize
                let gray = UI.colorU32(ImVec4(0.80, 0.80, 0.80, 1.0))
                dl.pointee.AddRectFilled(winPos, ImVec2(winPos.x + winSize.x, winPos.y + winSize.y), gray, 0, 0)
            }

            Spacing()

            // ── Icon + Filename ──
            Icon(for: item, size: 32, cache: entry.session.iconCache)
            SameLine(spacing: 8)
            CursorOffsetY(6)
            SetNextItemWidth(-1)
            InputText("##name_\(entry.id)", text: entry.$editName,
                      flags: Int32(ImGuiInputTextFlags_EnterReturnsTrue.rawValue))
                .onDeactivatedAfterEdit { [self] in
                    commitRenameIfNeeded()
                }

            Spacing()
            Separator()
            Spacing()

            // ── General Information ──

            infoRow("Kind:", Formatters.kindString(for: item))

            if item.isDirectory {
                if item.offspringCount > 0 {
                    infoRow("Size:", "\(item.offspringCount) items")
                }
            } else {
                let totalBytes = item.dataForkLength + item.resourceForkLength
                let diskSize = Formatters.formatSizeDisk(totalBytes)
                let exactBytes = Formatters.formatNumber(totalBytes)
                infoRow("Size:", "\(diskSize) (\(exactBytes) bytes)")
            }

            infoRow("Where:", "\(entry.session.volumeName):")

            Spacing()

            // ── Dates ──
            if let date = item.creationDate {
                infoRow("Created:", Formatters.formatDate(date))
            }
            if let date = item.modificationDate {
                infoRow("Modified:", Formatters.formatDate(date))
            }

            infoRow("Version:", "n/a")

            Spacing()
            Separator()
            Spacing()

            // ── Type/Creator ──
            if let fi = item.finderInfo, !item.isDirectory {
                infoRow("Type:", fi.fileType.stringValue)
                infoRow("Creator:", fi.creator.stringValue)

                Spacing()

                TextDisabled("Edit Type/Creator:")

                TextDisabled("Type:")
                SameLine(offsetFromStartX: labelCol)
                SetNextItemWidth(60)
                InputText("##edit_type_\(entry.id)", text: entry.$editType, bufferSize: 5)

                TextDisabled("Creator:")
                SameLine(offsetFromStartX: labelCol)
                SetNextItemWidth(60)
                InputText("##edit_creator_\(entry.id)", text: entry.$editCreator, bufferSize: 5)

                Spacing()
                Button("Apply##\(entry.id)", size: ImVec2(80, 0)) { [self] in
                    commitRenameIfNeeded()
                    entry.session.setTypeCreator(entry.item, type: entry.editType, creator: entry.editCreator)
                }
                SameLine(spacing: 8)
                Button("Detect##\(entry.id)", size: ImVec2(80, 0)) { [self] in
                    Task { @MainActor in
                        if let detected = await entry.session.detectFileType(entry.item) {
                            entry.editType = detected.type
                            entry.editCreator = detected.creator
                        }
                    }
                }

                Spacing()
                Separator()
                Spacing()
            }

            // ── Bottom row: Locked ──
            let isLocked = item.attributes.contains(.writeInhibit)
            Text(isLocked ? "Locked" : "")
            if item.attributes.contains(.invisible) {
                SameLine(spacing: 16)
                Text("Invisible")
            }
        }
    }

    private func commitRenameIfNeeded() {
        let trimmed = entry.editName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != entry.item.name else {
            entry.editName = entry.item.name
            return
        }
        let oldItem = entry.item
        entry.session.renameItem(oldItem, to: trimmed)
        entry.item.name = trimmed
    }

    @UIBuilder private func infoRow(_ label: String, _ value: String) -> Void {
        Text(label)
        SameLine(offsetFromStartX: labelCol)
        Text(value)
    }
}

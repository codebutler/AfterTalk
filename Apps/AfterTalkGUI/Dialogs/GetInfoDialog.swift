// GetInfoDialog.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 9 Finder Get Info window:
// Rename, full HFS Where path, Data & Resource fork breakdown,
// Type/Creator editing + auto-detect, 7-color Finder Label picker,
// and editable Locked / Invisible checkboxes.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol

/// State for a single open Get Info window.
@MainActor
final class GetInfoEntry {
    let windowID = UUID()
    nonisolated let id: UInt32
    var item: AFPFileInfo
    let session: BrowserSession
    @State var isOpen: Bool = true
    @State var editName: String
    @State var editType: String
    @State var editCreator: String
    @State var isLocked: Bool
    @State var isInvisible: Bool
    @State var selectedLabelPos: Int32

    init(item: AFPFileInfo, session: BrowserSession) {
        self.id = item.nodeID
        self.item = item
        self.session = session
        self.editName = item.name
        self.editType = item.finderInfo?.fileType.stringValue ?? ""
        self.editCreator = item.finderInfo?.creator.stringValue ?? ""
        self.isLocked = item.attributes.contains(.writeInhibit)
        self.isInvisible = item.attributes.contains(.invisible)
            || (item.finderInfo?.finderFlags.contains(.isInvisible) == true)
        let colorVal = item.finderInfo?.finderFlags.labelColor ?? 0
        self.selectedLabelPos = Int32(classicFinderLabels.firstIndex { $0.index == colorVal } ?? 0)
    }

    func refreshFrom(item updated: AFPFileInfo) {
        self.item = updated
        self.editName = updated.name
        self.editType = updated.finderInfo?.fileType.stringValue ?? ""
        self.editCreator = updated.finderInfo?.creator.stringValue ?? ""
        self.isLocked = updated.attributes.contains(.writeInhibit)
        self.isInvisible = updated.attributes.contains(.invisible)
            || (updated.finderInfo?.finderFlags.contains(.isInvisible) == true)
        let colorVal = updated.finderInfo?.finderFlags.labelColor ?? 0
        self.selectedLabelPos = Int32(classicFinderLabels.firstIndex { $0.index == colorVal } ?? 0)
    }
}

@MainActor
struct GetInfoDialog: Screen {
    let entry: GetInfoEntry
    var appState: AppState?

    private let labelCol: Float = 86

    @UIBuilder var body: Void {
        let item = entry.item
        SetNextWindowContentSize(ImVec2(310, 0))
        Window("\(item.name) Info###getinfo_\(entry.windowID)", open: entry.$isOpen, flags: ImGuiWindowFlags(
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
            | ImGuiWindowFlags_NoScrollbar.rawValue
            | ImGuiWindowFlags_NoResize.rawValue
        )) { [self] in
            OnWindowFocused { [self] in
                appState?._focusedGetInfo = entry
                appState?._focusedWindow = .getInfo(entry)
            }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in
                entry.isOpen = false
            }

            // Fill content area with Classic Mac OS 9 Platinum dialog gray (#DDDDDD)
            DrawList(.window) { dl in
                let winPos = UI.windowPos
                let winSize = UI.windowSize
                let gray = UI.colorU32(ImVec4(0.87, 0.87, 0.87, 1.0))
                dl.pointee.AddRectFilled(winPos, ImVec2(winPos.x + winSize.x, winPos.y + winSize.y), gray, 0, 0)
            }

            Spacing()

            // ── Icon + Filename ──
            Icon(for: item, size: 32, cache: entry.session.iconCache)
            SameLine(spacing: 8)
            CursorOffsetY(6)
            SetNextItemWidth(-1)
            InputText("##name_\(entry.windowID)", text: entry.$editName)
                .onSubmit { [self] in commitRenameIfNeeded() }
                .onDeactivatedAfterEdit { [self] in commitRenameIfNeeded() }

            Spacing()
            Separator()
            Spacing()

            // ── General Information ──
            infoRow("Kind:", Formatters.kindString(for: item))

            if item.isDirectory {
                let countStr = item.offspringCount == 1 ? "1 item" : "\(item.offspringCount) items"
                infoRow("Size:", countStr)
            } else {
                let totalBytes = item.dataForkLength + item.resourceForkLength
                let diskSize = Formatters.formatSizeDisk(totalBytes)
                let exactBytes = Formatters.formatNumber(totalBytes)
                infoRow("Size:", "\(diskSize) (\(exactBytes) bytes)")
                infoRow("Data Fork:", Formatters.formatSize(item.dataForkLength))
                infoRow("Resource Fork:", Formatters.formatSize(item.resourceForkLength))
            }

            infoRow("Where:", entry.session.hfsPath)

            Spacing()

            // ── Dates ──
            if let date = item.creationDate {
                infoRow("Created:", Formatters.formatDate(date))
            }
            if let date = item.modificationDate {
                infoRow("Modified:", Formatters.formatDate(date))
            }

            Spacing()
            Separator()
            Spacing()

            // ── Classic Mac Finder Label (7 colors + None) ──
            renderLabelPicker()

            Spacing()
            Separator()
            Spacing()

            // ── Type/Creator (files only) ──
            if !item.isDirectory {
                Text("Type:")
                SameLine(offsetFromStartX: labelCol)
                SetNextItemWidth(64)
                InputText("##edit_type_\(entry.windowID)", text: entry.$editType, bufferSize: 5)
                    .onSubmit { [self] in applyTypeCreator() }

                SameLine(spacing: 12)
                Text("Creator:")
                SameLine(spacing: 6)
                SetNextItemWidth(64)
                InputText("##edit_creator_\(entry.windowID)", text: entry.$editCreator, bufferSize: 5)
                    .onSubmit { [self] in applyTypeCreator() }

                Spacing()
                SetCursorPosX(labelCol)
                Button("Apply##\(entry.windowID)", size: ImVec2(76, 0)) { [self] in
                    commitRenameIfNeeded()
                    applyTypeCreator()
                }
                SameLine(spacing: 8)
                Button("Detect##\(entry.windowID)", size: ImVec2(76, 0)) { [self] in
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

            // ── Bottom row: Editable Locked & Invisible checkboxes ──
            if !item.isDirectory {
                let prevLocked = entry.isLocked
                Checkbox("Locked##\(entry.windowID)", value: entry.$isLocked)
                let _ = {
                    if entry.isLocked != prevLocked {
                        let newVal = entry.isLocked
                        entry.session.setLocked(entry.item, locked: newVal) { refreshed in
                            if let refreshed {
                                entry.refreshFrom(item: refreshed)
                            } else {
                                entry.isLocked = prevLocked
                            }
                        }
                    }
                }()
                SameLine(spacing: 18)
            }

            let prevInvisible = entry.isInvisible
            Checkbox("Invisible##\(entry.windowID)", value: entry.$isInvisible)
            let _ = {
                if entry.isInvisible != prevInvisible {
                    let newVal = entry.isInvisible
                    entry.session.setInvisible(entry.item, invisible: newVal) { refreshed in
                        if let refreshed {
                            entry.refreshFrom(item: refreshed)
                        } else {
                            entry.isInvisible = prevInvisible
                        }
                    }
                }
            }()

            Spacing()
        }
    }

    @UIBuilder private func renderLabelPicker() -> Void {
        Text("Label:")
        SameLine(offsetFromStartX: labelCol)

        let pos = Int(entry.selectedLabelPos)
        let currentLabel = (pos >= 0 && pos < classicFinderLabels.count)
            ? classicFinderLabels[pos]
            : classicFinderLabels[0]

        // Draw authentic 14x14 color swatch box beside the Label popup
        let swatchOrigin = UI.cursorScreenPos
        Dummy(size: ImVec2(14, 16))
        DrawList(.window) { dl in
            let pMin = ImVec2(swatchOrigin.x, swatchOrigin.y + 2)
            let pMax = ImVec2(swatchOrigin.x + 14, swatchOrigin.y + 16)
            dl.pointee.AddRectFilled(pMin, pMax, currentLabel.colorU32, 0, 0)
            dl.pointee.AddRect(pMin, pMax, IM_COL32(0, 0, 0, 255), 0, 0, 1.0)
        }

        SameLine(spacing: 6)
        let prevPos = entry.selectedLabelPos
        let names = classicFinderLabels.map(\.name)
        SetNextItemWidth(140)
        Combo("##label_\(entry.windowID)", currentItem: entry.$selectedLabelPos, items: names)
        let _ = {
            if entry.selectedLabelPos != prevPos {
                let newPos = Int(entry.selectedLabelPos)
                if newPos >= 0 && newPos < classicFinderLabels.count {
                    let colorIdx = classicFinderLabels[newPos].index
                    entry.session.setLabelColor(entry.item, colorIndex: colorIdx) { refreshed in
                        if let refreshed {
                            entry.refreshFrom(item: refreshed)
                        }
                    }
                }
            }
        }()
    }

    private func applyTypeCreator() {
        entry.session.setTypeCreator(entry.item, type: entry.editType, creator: entry.editCreator) { refreshed in
            if let refreshed {
                entry.refreshFrom(item: refreshed)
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
        entry.session.renameItem(oldItem, to: trimmed) { succeeded in
            if succeeded {
                entry.item.name = trimmed
            } else {
                entry.editName = oldItem.name
            }
        }
    }

    @UIBuilder private func infoRow(_ label: String, _ value: String) -> Void {
        Text(label)
        SameLine(offsetFromStartX: labelCol)
        TextWrapped(value)
    }
}

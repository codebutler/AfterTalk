// GetInfoDialog.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 8/9 Finder Get Info window:
// - Consistent small-system typography (bold 13px labels right-aligned to a single spine,
//   paired with regular 13px Geneva values — no mismatched font sizes).
// - Calm Classic Mac whitespace grouping (Kind/Size/Forks, Where, Created/Modified).
// - Editable filename, 7-color Finder Label picker, inline Type/Creator + Detect,
//   and Locked / Invisible checkboxes.

import Foundation
import SwiftImGui
import CImGui
import AFPProtocol
import ClassicMacFormats
import Utilities

/// State for a single open Get Info window.
@MainActor
final class GetInfoEntry {
    let windowID = UUID()
    nonisolated let id: UInt32
    var item: AFPFileInfo
    let session: BrowserSession
    /// The server and folder the item is in. The browser window may show another folder later.
    let location: String
    @State var isOpen: Bool = true
    @State var editName: String
    @State var editType: String
    @State var editCreator: String
    /// Values being saved. Enter ends the field and submits it, which are two events for one change.
    var savingName: String?
    var savingTypeCreator: [String]?
    /// How many changes the server has not answered yet.
    fileprivate var changesUnderWay = 0
    @State var isLocked: Bool
    @State var isInvisible: Bool
    @State var selectedLabelPos: Int32

    fileprivate static func editableFourCharCode(_ code: ClassicMacFormats.FourCharCode?) -> String {
        guard let code, code.value != 0 else { return "" }
        // Mac Roman, in which the code is saved. Control characters cannot be shown or typed.
        return code.bytes.map { $0 < 0x20 || $0 == 0x7F ? "." : MacRomanCodec.decode([$0]) ?? "." }.joined()
    }

    init(item: AFPFileInfo, session: BrowserSession) {
        self.id = item.nodeID
        self.item = item
        self.session = session
        self.location = session.location(of: item)
        self.editName = item.name
        self.editType = Self.editableFourCharCode(item.finderInfo?.fileType)
        self.editCreator = Self.editableFourCharCode(item.finderInfo?.creator)
        self.isLocked = item.attributes.contains(.writeInhibit)
        self.isInvisible = item.attributes.contains(.invisible)
            || (item.finderInfo?.finderFlags.contains(.isInvisible) == true)
        let colorVal = item.finderInfo?.finderFlags.labelColor ?? 0
        self.selectedLabelPos = Int32(classicFinderLabels.firstIndex { $0.index == colorVal } ?? 0)
    }

    /// Call when a change is sent, and the returned function with the answer: what the server has now, or
    /// `nil` after an error. While a later change is under way, the window keeps showing what was chosen.
    func beginChange(undo: @escaping @MainActor () -> Void = {}) -> @MainActor (AFPFileInfo?) -> Void {
        changesUnderWay += 1
        return { [self] refreshed in
            changesUnderWay -= 1
            guard let refreshed else { return undo() }
            if changesUnderWay == 0 {
                refreshFrom(item: refreshed)
            } else {
                item = refreshed
            }
        }
    }

    func refreshFrom(item updated: AFPFileInfo) {
        self.item = updated
        self.editName = updated.name
        self.editType = Self.editableFourCharCode(updated.finderInfo?.fileType)
        self.editCreator = Self.editableFourCharCode(updated.finderInfo?.creator)
        self.isLocked = updated.attributes.contains(.writeInhibit)
        self.isInvisible = updated.attributes.contains(.invisible)
            || (updated.finderInfo?.finderFlags.contains(.isInvisible) == true)
        let colorVal = updated.finderInfo?.finderFlags.labelColor ?? 0
        self.selectedLabelPos = Int32(classicFinderLabels.firstIndex { $0.index == colorVal } ?? 0)
    }
}

/// The Get Info window of a file, folder or volume.
@MainActor
struct GetInfoDialog: Screen {
    let entry: GetInfoEntry
    var appState: AppState?

    private static let infoLabels = [
        "Kind:", "Size:", "Data Fork:", "Resource Fork:",
        "Where:", "Created:", "Modified:", "Label:", "Type:"
    ]

    private let contentWidth: Float = 336

    @UIBuilder var body: Void {
        let item = entry.item
        let labelFont = FieldLabel.font
        let valueFont = AppFonts.genevaList ?? AppFonts.geneva
        let widestLabel = Self.infoLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 84
        let labelRightX = PlatinumForm.windowPadX + widestLabel + 4
        let valueX = labelRightX + 8
        let rightEdgeX = PlatinumForm.windowPadX + contentWidth

        Window("\(item.name) Info###getinfo_\(entry.windowID)",
               style: .fitted,
               open: entry.$isOpen,
               contentSize: ImVec2(contentWidth, 0)) { [self] in
            OnWindowFocused { [self] in
                appState?._focusedGetInfo = entry
                appState?._focusedWindow = .getInfo(entry)
            }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                entry.isOpen = false
            }

            Dummy(size: ImVec2(0, 2))

            // ── Header: 32x32 Icon + Editable Filename (authentic Mac OS 8/9 proportions) ──
            SetCursorPosX(PlatinumForm.windowPadX + 10)
            Icon(for: item, size: 32, cache: entry.session.iconCache)
            SameLine(spacing: 12)
            WithFont(valueFont) { [self] in
                CursorOffsetY(6)
                SetNextItemWidth(rightEdgeX - UI.cursorPos.x)
                InputText("##name_\(entry.windowID)", text: entry.$editName)
                    .onSubmit { [self] in commitRenameIfNeeded() }
                    .onDeactivatedAfterEdit { [self] in commitRenameIfNeeded() }
            }

            Dummy(size: ImVec2(0, 4))
            Separator()
            Dummy(size: ImVec2(0, 4))

            // ── General Information (right-aligned bold 13px labels + regular 13px Geneva values) ──
            LabelValueRow("Kind:", Formatters.kindString(for: item), labelRightX: labelRightX)

            if item.isDirectory {
                let countStr = item.offspringCount == 1 ? "1 item" : "\(item.offspringCount) items"
                LabelValueRow("Size:", countStr, labelRightX: labelRightX)
            } else {
                let totalBytes = item.totalForkLength
                let formattedSize = Formatters.formatSize(totalBytes)
                let exactBytes = Formatters.formatNumber(totalBytes)
                LabelValueRow("Size:", "\(formattedSize) (\(exactBytes) bytes)", labelRightX: labelRightX)
                LabelValueRow("Data Fork:", Formatters.formatSize(item.dataForkLength), labelRightX: labelRightX)
                LabelValueRow(
                    "Resource Fork:",
                    Formatters.formatSize(item.resourceForkLength),
                    labelRightX: labelRightX
                )
            }

            Dummy(size: ImVec2(0, 6))

            LabelValueRow("Where:", entry.location, labelRightX: labelRightX)

            Dummy(size: ImVec2(0, 6))

            if let date = item.creationDate {
                LabelValueRow("Created:", Formatters.formatDate(date), labelRightX: labelRightX)
            }
            if let date = item.modificationDate {
                LabelValueRow("Modified:", Formatters.formatDate(date), labelRightX: labelRightX)
            }

            Dummy(size: ImVec2(0, 4))
            Separator()
            Dummy(size: ImVec2(0, 4))

            // ── Classic Mac Finder Label (7 colors + None) ──
            renderLabelPicker(labelRightX: labelRightX, valueX: valueX, rightEdgeX: rightEdgeX, labelFont: labelFont, valueFont: valueFont)

            // ── Type / Creator + Detect on one tidy row (files only) ──
            if !item.isDirectory {
                Dummy(size: ImVec2(0, 4))
                FieldLabel("Type:", rightX: labelRightX)
                SameLine(offsetFromStartX: valueX)
                WithFont(valueFont) { [self] in
                    SetNextItemWidth(48)
                    InputText("##edit_type_\(entry.windowID)", text: Self.fourCharacters(entry.$editType))
                        .onSubmit { [self] in applyTypeCreator() }
                        .onDeactivatedAfterEdit { [self] in applyTypeCreator() }
                }

                SameLine(spacing: 8)
                WithFont(labelFont) {
                    Text("Creator:").alignTextToFramePadding()
                }
                SameLine(spacing: 5)
                WithFont(valueFont) { [self] in
                    SetNextItemWidth(48)
                    InputText("##edit_creator_\(entry.windowID)", text: Self.fourCharacters(entry.$editCreator))
                        .onSubmit { [self] in applyTypeCreator() }
                        .onDeactivatedAfterEdit { [self] in applyTypeCreator() }
                }

                SameLine(spacing: 8)
                let detectW = max(54, rightEdgeX - UI.cursorPos.x)
                WithFont(labelFont) { [self] in
                    Button("Detect##\(entry.windowID)", size: ImVec2(detectW, 0)) { [self] in
                        Task { @MainActor in
                            if let detected = await entry.session.detectFileType(entry.item) {
                                entry.editType = detected.type
                                entry.editCreator = detected.creator
                                applyTypeCreator()
                            }
                        }
                    }
                }
            }

            Dummy(size: ImVec2(0, 8))

            // ── Bottom row: Locked & Invisible checkboxes (aligned cleanly at bottom like Mac OS 8/9) ──
            WithFont(labelFont) { [self] in
                SetCursorPosX(valueX)
                if !item.isDirectory {
                    let prevLocked = entry.isLocked
                    Checkbox("Locked##\(entry.windowID)", value: entry.$isLocked)
                    let _ = {
                        if entry.isLocked != prevLocked {
                            let newVal = entry.isLocked
                            let finish = entry.beginChange { entry.isLocked = prevLocked }
                            entry.session.setLocked(entry.item, locked: newVal, completion: finish)
                        }
                    }()
                    SameLine(spacing: 24)
                }

                let prevInvisible = entry.isInvisible
                Checkbox("Invisible##\(entry.windowID)", value: entry.$isInvisible)
                let _ = {
                    if entry.isInvisible != prevInvisible {
                        let newVal = entry.isInvisible
                        let finish = entry.beginChange { entry.isInvisible = prevInvisible }
                        entry.session.setInvisible(entry.item, invisible: newVal, completion: finish)
                    }
                }()
            }

            Dummy(size: ImVec2(0, 2))
        }
    }

    @UIBuilder private func renderLabelPicker(
        labelRightX: Float,
        valueX: Float,
        rightEdgeX: Float,
        labelFont: UnsafeMutablePointer<ImFont>?,
        valueFont: UnsafeMutablePointer<ImFont>?
    ) -> Void {
        FieldLabel("Label:", rightX: labelRightX)
        SameLine(offsetFromStartX: valueX)

        let pos = Int(entry.selectedLabelPos)
        let currentLabel = (pos >= 0 && pos < classicFinderLabels.count)
            ? classicFinderLabels[pos]
            : classicFinderLabels[0]

        // Authentic 14x14 color swatch box vertically centered beside the Label popup
        let swatchOrigin = UI.cursorScreenPos
        Dummy(size: ImVec2(14, 18))
        let borderCol = UI.platinumSwatchBorderU32
        DrawList(.window) { dl in
            let pMin = ImVec2(swatchOrigin.x, swatchOrigin.y + 2)
            let pMax = ImVec2(swatchOrigin.x + 14, swatchOrigin.y + 16)
            dl.pointee.AddRectFilled(pMin, pMax, currentLabel.colorU32, 0, 0)
            dl.pointee.AddRect(pMin, pMax, borderCol, 0.0, Float(1.0), ImDrawFlags(0))
        }

        SameLine(spacing: 6)
        let prevPos = entry.selectedLabelPos
        let names = classicFinderLabels.map(\.name)
        let comboW = max(130, rightEdgeX - UI.cursorPos.x)
        WithFont(valueFont) { [self] in
            SetNextItemWidth(comboW)
            Combo("##label_\(entry.windowID)", currentItem: entry.$selectedLabelPos, items: names)
        }
        let _ = {
            if entry.selectedLabelPos != prevPos {
                let newPos = Int(entry.selectedLabelPos)
                if newPos >= 0 && newPos < classicFinderLabels.count {
                    let colorIdx = classicFinderLabels[newPos].index
                    let finish = entry.beginChange { entry.selectedLabelPos = prevPos }
                    entry.session.setLabelColor(entry.item, colorIndex: colorIdx, completion: finish)
                }
            }
        }()
    }

    /// Keeps a type or creator to four characters. A Mac Roman character such as "™" takes up to
    /// three bytes in the field, so limiting the field's bytes would cut it off.
    private static func fourCharacters(_ text: Binding<String>) -> Binding<String> {
        Binding(get: { text.value }, set: { text.value = String($0.prefix(4)) })
    }

    private func applyTypeCreator() {
        let current = entry.savingTypeCreator ?? [
            GetInfoEntry.editableFourCharCode(entry.item.finderInfo?.fileType),
            GetInfoEntry.editableFourCharCode(entry.item.finderInfo?.creator),
        ]
        let typed = [entry.editType, entry.editCreator]
        guard typed != current else { return }
        entry.savingTypeCreator = typed
        let finish = entry.beginChange()
        entry.session.setTypeCreator(
            entry.item,
            type: typed[0] == current[0] ? nil : typed[0],
            creator: typed[1] == current[1] ? nil : typed[1]
        ) { refreshed in
            if entry.savingTypeCreator == typed { entry.savingTypeCreator = nil }
            finish(refreshed)
        }
    }

    private func commitRenameIfNeeded() {
        let newName = entry.editName
        guard !newName.isEmpty, newName != entry.item.name else {
            entry.editName = entry.item.name
            return
        }
        guard entry.savingName != newName else { return }
        entry.savingName = newName
        let oldItem = entry.item
        entry.changesUnderWay += 1
        entry.session.renameItem(oldItem, to: newName) { succeeded in
            entry.changesUnderWay -= 1
            entry.savingName = nil
            if succeeded {
                entry.item.name = newName
            } else if !entry.session.isOperationRunning {
                // While another change runs, the typed name stays and can be tried again.
                entry.editName = oldItem.name
            }
        }
    }
}

// UnpackSummaryBanner.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum completion alert modal shown after a local or
// remote multi-layer Classic Mac archive unpack finishes.
//
// Strictly follows Platinum Alert HIG:
// - Standard modal alert window with `AlwaysAutoResize` and zero dead space
// - 32x32 Classic Mac icon (folder icon, or Caution triangle if notes/warnings)
// - Bold Charcoal headline ("Unpacked <archive>") + Geneva wrapped summary
//   ("Extracted 14 files and 3 folders (2.4 MB) via BinHex 4.0 -> StuffIt 5 -> Disk Copy 4.2.")
// - Right-aligned default-ringed "OK" button; Return / Escape dismisses cleanly

import Foundation
import SwiftImGui
import CImGui

@MainActor
struct UnpackSummaryBanner: Screen {
    let session: BrowserSession

    private let dialogWidth: Float = 420
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        if let notice = session.unpackSummary {
            let isOpenBinding = Binding<Bool>(
                get: { session.unpackSummary != nil },
                set: { if !$0 { session.unpackSummary = nil } }
            )

            Window(
                "Unpack Complete###unpack_complete_\(session.id)",
                open: isOpenBinding,
                size: ImVec2(dialogWidth, 0),
                sizeCondition: .always,
                isModal: true,
                flags: windowFlags
            ) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), allowInTextInput: true) { [self] in
                    session.unpackSummary = nil
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), allowInTextInput: true) { [self] in
                    session.unpackSummary = nil
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    session.unpackSummary = nil
                }

                let innerW = dialogWidth - 28
                let iconColW: Float = 44
                let textWrapW = max(120, innerW - iconColW)

                let rowOrigin = UI.cursorPos
                if notice.warnings.isEmpty {
                    Image(textureID: SystemIconTextures.shared.folder32, size: ImVec2(32, 32))
                } else {
                    renderCautionIcon32()
                }

                SetCursorPos(ImVec2(rowOrigin.x + iconColW, rowOrigin.y))
                Group {
                    Text("Unpacked \(notice.sourceName)").wrapped(at: rowOrigin.x + iconColW + textWrapW)
                    Spacing()
                    Caption(Self.summarySentence(for: notice), wrapped: true)

                    if !notice.warnings.isEmpty {
                        Spacing()
                        let visibleWarnings = Array(notice.warnings.prefix(3))
                        let extraCount = notice.warnings.count - visibleWarnings.count
                        let suffix = extraCount > 0 ? " (and \(extraCount) more)" : ""
                        let notesPrefix = notice.warnings.count == 1 ? "Note: " : "Notes: "
                        Caption(
                            notesPrefix + visibleWarnings.joined(separator: "; ") + suffix,
                            wrapped: true
                        )
                    }
                }

                Spacing()
                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("OK", minWidth: 80, isDefault: true) { [self] in
                            session.unpackSummary = nil
                        },
                    ],
                    width: innerW
                )
            }
        }
    }

    static func summarySentence(for notice: UnpackSummaryNotice) -> String {
        let filePart: String? = {
            guard notice.filesWritten > 0 else { return nil }
            return notice.filesWritten == 1 ? "1 file" : "\(notice.filesWritten) files"
        }()
        let dirPart: String? = {
            guard notice.directoriesCreated > 0 else { return nil }
            return notice.directoriesCreated == 1 ? "1 folder" : "\(notice.directoriesCreated) folders"
        }()
        let sizePart = Formatters.formatSize(notice.totalBytes)

        let counts: String
        switch (filePart, dirPart) {
        case let (f?, d?):
            counts = "Extracted \(f) and \(d) (\(sizePart))"
        case let (f?, nil):
            counts = "Extracted \(f) (\(sizePart))"
        case let (nil, d?):
            counts = "Extracted \(d) (\(sizePart))"
        case (nil, nil):
            counts = "Archive unpacked (\(sizePart))"
        }

        let trimmedChain = notice.layerChain.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedChain.isEmpty {
            return "\(counts)."
        }
        return "\(counts) via \(trimmedChain)."
    }

    @UIBuilder private func renderCautionIcon32() -> Void {
        let size: Float = 32
        Canvas(width: size, height: size) { dl, rect in
            let top = ImVec2(rect.minX + size * 0.5, rect.minY + 2)
            let botLeft = ImVec2(rect.minX + 2, rect.maxY - 3)
            let botRight = ImVec2(rect.maxX - 2, rect.maxY - 3)
            let fillCol = IM_COL32(255, 204, 0, 255)
            let borderCol = IM_COL32(0, 0, 0, 255)
            dl.pointee.AddTriangleFilled(top, botRight, botLeft, fillCol)
            dl.pointee.AddTriangle(top, botRight, botLeft, borderCol, 2.0)
            let cx = rect.minX + size * 0.5
            dl.pointee.AddRectFilled(
                ImVec2(cx - 2.0, rect.minY + 10.0),
                ImVec2(cx + 2.0, rect.minY + 20.0),
                borderCol,
                0,
                0
            )
            dl.pointee.AddRectFilled(
                ImVec2(cx - 2.0, rect.minY + 22.5),
                ImVec2(cx + 2.0, rect.minY + 26.0),
                borderCol,
                0,
                0
            )
        }
    }
}

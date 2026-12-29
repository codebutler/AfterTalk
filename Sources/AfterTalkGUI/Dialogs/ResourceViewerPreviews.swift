// ResourceViewerPreviews.swift
// AfterTalkGUI
//
// Period-authentic Mac OS 8/9 Platinum ResEdit preview components for ResourceViewerDialog:
// - Interactive miniature Dialog/Alert/Window wireframe canvas ('DLOG'/'DITL'/'ALRT'/'WIND')
// - Menu bar & dropdown menu preview ('MENU'/'MBAR')
// - Cursor pixel preview with hotspot crosshair & 1-bit mask ('CURS'/'crsr')
// - Tiled pattern swatch preview ('PAT '/'ppat')
// - Color icon & icon family preview with 1-bit mask ('cicn'/'icl8'/'icl4'/'ICN#'/'ics8'/'ics4'/'ics#')
// - Bitmap font metrics, live sample text renderer ('NFNT'/'FONT')
// - Interactive color swatch grid with 8-bit/16-bit RGB inspector ('clut'/'pltt')
// - Structured metadata tables ('vers'/'STR '/'STR#'/'BNDL'/'FREF'/'SIZE'/'cfrg')
// - Scrollable Motorola 68000 disassembler with A-line Mac Toolbox trap annotations ('CODE'/'DRVR'/'WDEF'/...)

import Foundation
import CImGui
import SwiftImGui
import ClassicMacArchives
import Utilities

// MARK: - Shared Platinum Canvas Helpers

private enum ResEditCanvasStyle {
    /// Draws a classic subtle transparency checkerboard inside `rect`.
    static func drawCheckerboard(
        dl: UnsafeMutablePointer<ImDrawList>,
        minX: Float,
        minY: Float,
        maxX: Float,
        maxY: Float,
        cell: Float = 6
    ) {
        let dark = UI.isDarkMode
        let c1: ImU32 = dark ? IM_COL32(52, 52, 58, 255) : IM_COL32(236, 236, 236, 255)
        let c2: ImU32 = dark ? IM_COL32(38, 38, 44, 255) : IM_COL32(212, 212, 212, 255)
        dl.pointee.AddRectFilled(ImVec2(minX, minY), ImVec2(maxX, maxY), c1, 0, 0)
        var y = minY
        var row = 0
        while y < maxY {
            let y2 = min(maxY, y + cell)
            var x = minX + (row % 2 == 0 ? 0 : cell)
            while x < maxX {
                let x2 = min(maxX, x + cell)
                dl.pointee.AddRectFilled(ImVec2(x, y), ImVec2(x2, y2), c2, 0, 0)
                x += cell * 2
            }
            y += cell
            row += 1
        }
    }

    /// Draws a crisp recessed 1px Platinum well border around `rect`.
    static func drawWellBorder(
        dl: UnsafeMutablePointer<ImDrawList>,
        minX: Float,
        minY: Float,
        maxX: Float,
        maxY: Float
    ) {
        dl.pointee.AddRect(
            ImVec2(minX, minY),
            ImVec2(maxX, maxY),
            UI.platinumRecessedBorderU32,
            0, 0, 1.0
        )
    }

    /// Draws an RGBA8888 bitmap as razor-sharp nearest-neighbor pixel blocks (zero bilinear blur)
    /// for small pixel-art resources (cursors, patterns, 16x16/32x32 icons and masks).
    static func drawPixelGrid(
        dl: UnsafeMutablePointer<ImDrawList>,
        rgba: [UInt8],
        width: Int,
        height: Int,
        originX: Float,
        originY: Float,
        scale: Float
    ) {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return }
        for y in 0..<height {
            let py1 = (originY + Float(y) * scale).rounded()
            let py2 = (originY + Float(y + 1) * scale).rounded()
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let a = rgba[idx + 3]
                if a == 0 { continue }
                let px1 = (originX + Float(x) * scale).rounded()
                let px2 = (originX + Float(x + 1) * scale).rounded()
                dl.pointee.AddRectFilled(
                    ImVec2(px1, py1),
                    ImVec2(px2, py2),
                    IM_COL32(rgba[idx], rgba[idx + 1], rgba[idx + 2], a),
                    0, 0
                )
            }
        }
    }

    static var standardTableFlags: ImGuiTableFlags {
        ImGuiTableFlags(
            ImGuiTableFlags_BordersInnerV.rawValue |
            ImGuiTableFlags_BordersInnerH.rawValue |
            ImGuiTableFlags_BordersOuter.rawValue |
            ImGuiTableFlags_RowBg.rawValue |
            ImGuiTableFlags_SizingStretchProp.rawValue
        )
    }
}

// MARK: - Interactive Miniature Dialog / Alert / Window Wireframe

/// Renders a scaled, period-authentic Classic Mac OS 8/9 wireframe for `'DLOG'`, `'DITL'`,
/// `'ALRT'`, and `'WIND'` resources inside a recessed Platinum canvas.
@MainActor
struct DialogWireframeCanvas: Screen {
    let bounds: MacRect
    let title: String
    let procID: Int16
    let hasGoAway: Bool
    let items: [MacDITLResource.Item]
    let defaultItemIndex: Int
    let selectedItemIndex: Int
    let width: Float
    let height: Float

    @UIBuilder var body: Void {
        let canvasW = max(180, width)
        let canvasH = max(110, height)
        let logicalW = Float(max(80, bounds.width))
        let logicalH = Float(max(44, bounds.height))
        let hasTitle = MacWindowTemplateHelpers.hasTitleBar(procID)
        let isDoubleModal = MacWindowTemplateHelpers.isModalDoubleBorder(procID)
        let titleBarLogicalH: Float = hasTitle ? 18 : 0

        let pad: Float = 14
        let availW = max(60, canvasW - pad * 2)
        let availH = max(50, canvasH - pad * 2)
        let scale = min(1.0, min(availW / logicalW, availH / (logicalH + titleBarLogicalH)))
        let drawW = (logicalW * scale).rounded()
        let drawH = (logicalH * scale).rounded()
        let titleBarH = (titleBarLogicalH * scale).rounded()
        let totalH = drawH + titleBarH

        let dark = UI.isDarkMode
        let bgWellCol: ImU32 = dark ? IM_COL32(28, 28, 34, 255) : IM_COL32(204, 204, 204, 255)
        let dialogFill: ImU32 = dark ? IM_COL32(46, 46, 52, 255) : IM_COL32(221, 221, 221, 255)
        let titleFill: ImU32 = dark ? IM_COL32(58, 58, 66, 255) : IM_COL32(228, 228, 228, 255)
        let whiteWell: ImU32 = dark ? IM_COL32(26, 26, 30, 255) : IM_COL32(255, 255, 255, 255)
        let inkCol: ImU32 = dark ? IM_COL32(236, 236, 240, 255) : IM_COL32(0, 0, 0, 255)
        let mutedCol: ImU32 = dark ? IM_COL32(148, 148, 160, 255) : IM_COL32(102, 102, 102, 255)
        let shadowCol: ImU32 = IM_COL32(0, 0, 0, dark ? 140 : 85)
        let highlightCol: ImU32 = UI.colorU32(UI.platinumHighlightColor)
        let stripeCol: ImU32 = dark ? IM_COL32(84, 84, 96, 255) : IM_COL32(153, 153, 153, 255)

        GenevaScope {
        Canvas(width: canvasW, height: canvasH) { dl, rect in
            // Recessed desktop preview well
            dl.pointee.AddRectFilled(ImVec2(rect.minX, rect.minY), ImVec2(rect.maxX, rect.maxY), bgWellCol, 0, 0)
            ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)

            let wx = (rect.minX + (canvasW - drawW) * 0.5).rounded()
            let wy = (rect.minY + (canvasH - totalH) * 0.5).rounded()
            let contentTop = wy + titleBarH

            // Classic 1-2px Mac window drop shadow
            dl.pointee.AddRectFilled(
                ImVec2(wx + 2, wy + 2),
                ImVec2(wx + drawW + 2, wy + totalH + 2),
                shadowCol, 0, 0
            )

            // Window interior
            dl.pointee.AddRectFilled(ImVec2(wx, wy), ImVec2(wx + drawW, wy + totalH), dialogFill, 0, 0)

            // Outer frame (double border for dBoxProc / ALRT)
            if isDoubleModal {
                dl.pointee.AddRect(ImVec2(wx - 3, wy - 3), ImVec2(wx + drawW + 3, wy + totalH + 3), inkCol, 0, 0, 1.5)
                dl.pointee.AddRect(ImVec2(wx - 1, wy - 1), ImVec2(wx + drawW + 1, wy + totalH + 1), dialogFill, 0, 0, 1.0)
            }
            dl.pointee.AddRect(ImVec2(wx, wy), ImVec2(wx + drawW, wy + totalH), inkCol, 0, 0, 1.0)

            // Classic Mac striped title bar
            if hasTitle && titleBarH >= 8 {
                dl.pointee.AddRectFilled(ImVec2(wx + 1, wy + 1), ImVec2(wx + drawW - 1, contentTop), titleFill, 0, 0)
                dl.pointee.AddLine(ImVec2(wx, contentTop), ImVec2(wx + drawW, contentTop), inkCol, 1.0)
                // Horizontal Platinum pinstripes
                var sy = wy + 3
                while sy < contentTop - 2 {
                    dl.pointee.AddLine(ImVec2(wx + 4, sy), ImVec2(wx + drawW - 4, sy), stripeCol, 1.0)
                    sy += 2
                }
                // Close box
                if hasGoAway {
                    let cb = max(6, min(10, titleBarH - 6))
                    let cx = wx + 6
                    let cy = (wy + (titleBarH - cb) * 0.5).rounded()
                    dl.pointee.AddRectFilled(ImVec2(cx, cy), ImVec2(cx + cb, cy + cb), titleFill, 0, 0)
                    dl.pointee.AddRect(ImVec2(cx, cy), ImVec2(cx + cb, cy + cb), inkCol, 0, 0, 1.0)
                }
                // Centered title text
                if !title.isEmpty {
                    let displayTitle = String(title.prefix(32))
                    let tSize = UI.calcTextSize(displayTitle)
                    let tx = (wx + (drawW - tSize.x) * 0.5).rounded()
                    let ty = (wy + (titleBarH - tSize.y) * 0.5).rounded()
                    dl.pointee.AddRectFilled(
                        ImVec2(max(wx + 2, tx - 4), wy + 1),
                        ImVec2(min(wx + drawW - 2, tx + tSize.x + 4), contentTop - 1),
                        titleFill, 0, 0
                    )
                    displayTitle.withCString { cstr in
                        dl.pointee.AddText(ImVec2(max(wx + 4, tx), ty), inkCol, cstr, nil)
                    }
                }
            }

            // Render each DITL item in local coordinates
            let originLeft = Float(min(0, Int(bounds.left) < 0 ? Int(bounds.left) : 0))
            let originTop = Float(min(0, Int(bounds.top) < 0 ? Int(bounds.top) : 0))
            _ = (originLeft, originTop)

            for item in items {
                let ix1 = (wx + Float(item.bounds.left) * scale).rounded()
                let iy1 = (contentTop + Float(item.bounds.top) * scale).rounded()
                let ix2 = (wx + Float(item.bounds.right) * scale).rounded()
                let iy2 = (contentTop + Float(item.bounds.bottom) * scale).rounded()
                guard ix2 > ix1 && iy2 > iy1 else { continue }

                let isSel = (item.index == selectedItemIndex)
                let borderCol = isSel ? highlightCol : inkCol
                let borderThick: Float = isSel ? 2.0 : 1.0

                switch item.kind {
                case .button:
                    let btnFill: ImU32 = dark ? IM_COL32(64, 64, 72, 255) : IM_COL32(238, 238, 238, 255)
                    dl.pointee.AddRectFilled(ImVec2(ix1, iy1), ImVec2(ix2, iy2), btnFill, 3.0, 0)
                    dl.pointee.AddRect(ImVec2(ix1, iy1), ImVec2(ix2, iy2), borderCol, 3.0, 0, borderThick)
                    if item.index == defaultItemIndex {
                        dl.pointee.AddRect(
                            ImVec2(ix1 - 3, iy1 - 3),
                            ImVec2(ix2 + 3, iy2 + 3),
                            isSel ? highlightCol : inkCol,
                            5.0, 0, 2.0
                        )
                    }
                    let label = String((item.text.isEmpty ? "OK" : item.text).prefix(18))
                    let sz = UI.calcTextSize(label)
                    let lx = (ix1 + max(2, (ix2 - ix1 - sz.x) * 0.5)).rounded()
                    let ly = (iy1 + max(1, (iy2 - iy1 - sz.y) * 0.5)).rounded()
                    label.withCString { cstr in
                        dl.pointee.AddText(ImVec2(lx, ly), item.isEnabled ? inkCol : mutedCol, cstr, nil)
                    }

                case .checkBox:
                    let box = max(8, min(11, iy2 - iy1 - 2))
                    let by = (iy1 + (iy2 - iy1 - box) * 0.5).rounded()
                    dl.pointee.AddRectFilled(ImVec2(ix1, by), ImVec2(ix1 + box, by + box), whiteWell, 0, 0)
                    dl.pointee.AddRect(ImVec2(ix1, by), ImVec2(ix1 + box, by + box), borderCol, 0, 0, borderThick)
                    let label = String(item.text.prefix(40))
                    label.withCString { cstr in
                        dl.pointee.AddText(ImVec2(ix1 + box + 4, by - 1), inkCol, cstr, nil)
                    }

                case .radioButton:
                    let r = max(4, min(5.5, (iy2 - iy1) * 0.35))
                    let cx = (ix1 + r + 1).rounded()
                    let cy = (iy1 + (iy2 - iy1) * 0.5).rounded()
                    dl.pointee.AddCircleFilled(ImVec2(cx, cy), r, whiteWell, 14)
                    dl.pointee.AddCircle(ImVec2(cx, cy), r, borderCol, 14, borderThick)
                    let label = String(item.text.prefix(40))
                    label.withCString { cstr in
                        dl.pointee.AddText(ImVec2(cx + r + 5, cy - r - 1), inkCol, cstr, nil)
                    }

                case .editText:
                    dl.pointee.AddRectFilled(ImVec2(ix1, iy1), ImVec2(ix2, iy2), whiteWell, 0, 0)
                    dl.pointee.AddRect(ImVec2(ix1, iy1), ImVec2(ix2, iy2), borderCol, 0, 0, borderThick)
                    if !item.text.isEmpty {
                        let snippet = String(item.text.prefix(44))
                        snippet.withCString { cstr in
                            dl.pointee.AddText(ImVec2(ix1 + 3, iy1 + 2), inkCol, cstr, nil)
                        }
                    }

                case .staticText:
                    if isSel {
                        dl.pointee.AddRect(ImVec2(ix1, iy1), ImVec2(ix2, iy2), highlightCol, 0, 0, 1.5)
                    }
                    let firstLine = item.text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? item.text
                    let snippet = String(firstLine.prefix(54))
                    snippet.withCString { cstr in
                        dl.pointee.AddText(ImVec2(ix1 + 1, iy1 + 1), inkCol, cstr, nil)
                    }

                case .icon, .picture, .control, .userItem, .helpItem, .unknown:
                    dl.pointee.AddRectFilled(ImVec2(ix1, iy1), ImVec2(ix2, iy2), whiteWell, 0, 0)
                    dl.pointee.AddRect(ImVec2(ix1, iy1), ImVec2(ix2, iy2), isSel ? highlightCol : mutedCol, 0, 0, borderThick)
                    let tag: String = switch item.kind {
                    case .icon: "ICON"
                    case .picture: "PICT"
                    case .control: "CNTL"
                    case .userItem: "USER"
                    default: "#\(item.index)"
                    }
                    tag.withCString { cstr in
                        dl.pointee.AddText(ImVec2(ix1 + 3, iy1 + 2), mutedCol, cstr, nil)
                    }
                }
            }
        }
        }
    }
}

// MARK: - ResEdit Structured Preview Sections

/// Namespace of declarative `@UIBuilder` renderers for each ``DecodedMacResource`` variant.
@MainActor
enum ResourceViewerPreviews {

    // MARK: - Dialog / Alert / Window Templates

    @UIBuilder static func renderDLOG(
        _ dlog: MacDLOGResource,
        ditl: MacDITLResource?,
        state: ResourceViewerState
    ) -> Void {
        ContentRegion { avail in
            DialogWireframeCanvas(
                bounds: dlog.bounds,
                title: dlog.title,
                procID: dlog.procID,
                hasGoAway: dlog.hasGoAway,
                items: ditl?.items ?? [],
                defaultItemIndex: 1,
                selectedItemIndex: state.selectedDITLItemIndex,
                width: max(200, avail.x - 4),
                height: 184
            )
        }
        Spacing()
        GenevaScope {
            Text("Title: \(dlog.title.isEmpty ? "(untitled)" : dlog.title), DITL #\(dlog.ditlID)")
            Caption("Bounds: \(dlog.bounds.description), Proc: \(dlog.procName)")
            let flagsText = "Visible: \(dlog.isVisible ? "Yes" : "No"), Close Box: \(dlog.hasGoAway ? "Yes" : "No"), RefCon: 0x\(dlog.refCon.hex(8))"
            if let pos = dlog.positioningLabel {
                Caption("\(flagsText), \(pos)")
            } else {
                Caption(flagsText)
            }
        }
        if let ditl {
            Spacing()
            renderDITLItemTable(ditl, state: state)
        } else {
            Spacing()
            Caption("Companion 'DITL' #\(dlog.ditlID) not present in this resource fork.")
        }
    }

    @UIBuilder static func renderDITL(_ ditl: MacDITLResource, state: ResourceViewerState) -> Void {
        let enc = ditl.enclosingBounds
        let padded = MacRect(
            top: enc.top,
            left: enc.left,
            bottom: enc.bottom &+ 12,
            right: enc.right &+ 12
        )
        ContentRegion { avail in
            DialogWireframeCanvas(
                bounds: padded,
                title: "DITL Wireframe",
                procID: 1,
                hasGoAway: false,
                items: ditl.items,
                defaultItemIndex: 1,
                selectedItemIndex: state.selectedDITLItemIndex,
                width: max(200, avail.x - 4),
                height: 176
            )
        }
        Spacing()
        renderDITLItemTable(ditl, state: state)
    }

    @UIBuilder static func renderALRT(
        _ alrt: MacALRTResource,
        ditl: MacDITLResource?,
        state: ResourceViewerState
    ) -> Void {
        let stage1Default = (alrt.stages.first?.boldOutlineCancel == true) ? 2 : 1
        ContentRegion { avail in
            DialogWireframeCanvas(
                bounds: alrt.bounds,
                title: "Alert",
                procID: 1,
                hasGoAway: false,
                items: ditl?.items ?? [],
                defaultItemIndex: stage1Default,
                selectedItemIndex: state.selectedDITLItemIndex,
                width: max(200, avail.x - 4),
                height: 168
            )
        }
        Spacing()
        GenevaScope {
            Text("DITL #\(alrt.ditlID), Bounds: \(alrt.bounds.description), Stages: 0x\(alrt.stagesRaw.hex(4))")
            if let pos = alrt.positioningLabel {
                Caption("Positioning: \(pos)")
            }
        }
        Spacing()
        ListFontScope {
            Table("##alrt_stages", columns: 4, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("Stage", flags: 0, initWidthOrWeight: 0.18)
                TableSetupColumn("Default Button", flags: 0, initWidthOrWeight: 0.30)
                TableSetupColumn("Draw Alert", flags: 0, initWidthOrWeight: 0.24)
                TableSetupColumn("Sound Beeps", flags: 0, initWidthOrWeight: 0.28)
                TableHeadersRow()
                ForEachIndex(0..<alrt.stages.count) { i in
                    let s = alrt.stages[i]
                    TableNextRow()
                    TableNextColumn(); Text("Stage \(s.stageNumber)")
                    TableNextColumn(); Text(s.boldOutlineCancel ? "Cancel (Item 2)" : "OK (Item 1)")
                    TableNextColumn(); Text(s.drawAlert ? "Visible" : "Invisible")
                    TableNextColumn(); Text(s.soundCount == 0 ? "Silent" : "\(s.soundCount) beep\(s.soundCount == 1 ? "" : "s")")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
        if let ditl {
            Spacing()
            renderDITLItemTable(ditl, state: state)
        }
    }

    @UIBuilder static func renderWIND(_ wind: MacWINDResource) -> Void {
        ContentRegion { avail in
            DialogWireframeCanvas(
                bounds: wind.bounds,
                title: wind.title.isEmpty ? "Untitled" : wind.title,
                procID: wind.procID,
                hasGoAway: wind.hasGoAway,
                items: [],
                defaultItemIndex: -1,
                selectedItemIndex: -1,
                width: max(200, avail.x - 4),
                height: 176
            )
        }
        Spacing()
        renderKeyValueTable(id: "##wind_props", rows: [
            ("Title", wind.title.isEmpty ? "(untitled)" : wind.title),
            ("Bounds", wind.bounds.description),
            ("Window Proc", wind.procName),
            ("Initially Visible", wind.isVisible ? "Yes" : "No"),
            ("Close (Go-Away) Box", wind.hasGoAway ? "Yes" : "No"),
            ("RefCon", "0x\(wind.refCon.hex(8))"),
            ("System 7 Positioning", wind.positioningLabel ?? "None"),
        ])
    }

    @UIBuilder private static func renderDITLItemTable(_ ditl: MacDITLResource, state: ResourceViewerState) -> Void {
        Caption("Dialog Items (\(ditl.items.count)) — click a row to highlight in wireframe:")
        ListFontScope {
            Table("##ditl_items", columns: 5, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("#", flags: 0, initWidthOrWeight: 0.06)
                TableSetupColumn("Kind", flags: 0, initWidthOrWeight: 0.16)
                TableSetupColumn("Bounds", flags: 0, initWidthOrWeight: 0.30)
                TableSetupColumn("State", flags: 0, initWidthOrWeight: 0.13)
                TableSetupColumn("Title / Payload", flags: 0, initWidthOrWeight: 0.35)
                TableHeadersRow()
                ForEachIndex(0..<ditl.items.count) { i in
                    let item = ditl.items[i]
                    let isSel = (state.selectedDITLItemIndex == item.index)
                    TableNextRow()
                    TableNextColumn()
                    Selectable("\(item.index)##ditl_row_\(item.index)",
                               selected: .constant(isSel),
                               flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue)) {
                        state.selectedDITLItemIndex = isSel ? -1 : item.index
                    }
                    TableNextColumn(); Text(item.kind.rawValue)
                    TableNextColumn(); Text("(\(item.bounds.left),\(item.bounds.top))-(\(item.bounds.right),\(item.bounds.bottom))")
                    TableNextColumn(); Text(item.isEnabled ? "Enabled" : "Disabled")
                    TableNextColumn()
                    let payload: String = if !item.text.isEmpty {
                        item.text.replacingOccurrences(of: "\n", with: " ")
                    } else if let rid = item.resourceID {
                        "Res ID #\(rid)"
                    } else {
                        "—"
                    }
                    Text(payload)
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - MENU & MBAR Previews

    @UIBuilder static func renderMENU(_ menu: MacMENUResource) -> Void {
        GenevaScope {
            Text("Menu Title: \"\(menu.title)\", Menu ID: \(menu.menuID), MDEF: \(menu.procID)")
            Caption("\(menu.items.count) item\(menu.items.count == 1 ? "" : "s"), Menu \(menu.isMenuEnabled ? "Enabled" : "Disabled"), Enable Mask: 0x\(menu.enableFlags.hex(8))")
        }
        Spacing()
        ListFontScope {
            Table("##menu_items", columns: 6, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("#", flags: 0, initWidthOrWeight: 0.08)
                TableSetupColumn("Title", flags: 0, initWidthOrWeight: 0.34)
                TableSetupColumn("Key", flags: 0, initWidthOrWeight: 0.12)
                TableSetupColumn("Mark / Sub", flags: 0, initWidthOrWeight: 0.16)
                TableSetupColumn("Style", flags: 0, initWidthOrWeight: 0.16)
                TableSetupColumn("State", flags: 0, initWidthOrWeight: 0.14)
                TableHeadersRow()
                ForEachIndex(0..<menu.items.count) { i in
                    let item = menu.items[i]
                    TableNextRow()
                    TableNextColumn(); Text("\(item.index)")
                    TableNextColumn(); Text(item.isSeparator ? "──────────" : item.title)
                    TableNextColumn(); Text(item.keyEquivalent.map { "Cmd-\($0)" } ?? "—")
                    TableNextColumn()
                    if let sub = item.submenuID {
                        Text("Sub #\(sub)")
                    } else if let mk = item.markChar {
                        Text(mk)
                    } else {
                        Text("—")
                    }
                    TableNextColumn(); Text(item.styleLabel)
                    TableNextColumn(); Text(item.isSeparator ? "Divider" : (item.isEnabled ? "Enabled" : "Disabled"))
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    @UIBuilder static func renderMBAR(_ mbar: MacMBARResource, menus: [MacMENUResource]) -> Void {
        let byID = Dictionary(menus.map { ($0.menuID, $0) }, uniquingKeysWith: { a, _ in a })
        let barTitles: [String] = mbar.menuIDs.map { mid in
            byID[mid]?.title ?? "MENU #\(mid)"
        }

        // Authentic Classic Mac menu bar strip preview
        ContentRegion { avail in
            let w = max(200, avail.x - 4)
            let dark = UI.isDarkMode
            let barFill: ImU32 = dark ? IM_COL32(48, 48, 56, 255) : IM_COL32(238, 238, 238, 255)
            let inkCol: ImU32 = dark ? IM_COL32(236, 236, 240, 255) : IM_COL32(0, 0, 0, 255)
            Canvas(width: w, height: 26) { dl, rect in
                dl.pointee.AddRectFilled(ImVec2(rect.minX, rect.minY), ImVec2(rect.maxX, rect.maxY), barFill, 0, 0)
                ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                var penX = rect.minX + 10
                let textY = (rect.minY + (26 - UI.fontSize) * 0.5).rounded()
                for title in barTitles {
                    let clean = title.hasPrefix("Apple") ? "Apple" : title
                    let sz = UI.calcTextSize(clean)
                    if penX + sz.x + 8 > rect.maxX { break }
                    clean.withCString { cstr in
                        dl.pointee.AddText(ImVec2(penX, textY), inkCol, cstr, nil)
                    }
                    penX += sz.x + 16
                }
            }
        }
        Spacing()
        ListFontScope {
            Table("##mbar_list", columns: 4, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("Order", flags: 0, initWidthOrWeight: 0.14)
                TableSetupColumn("MENU ID", flags: 0, initWidthOrWeight: 0.18)
                TableSetupColumn("Menu Title", flags: 0, initWidthOrWeight: 0.44)
                TableSetupColumn("Items", flags: 0, initWidthOrWeight: 0.24)
                TableHeadersRow()
                ForEachIndex(0..<mbar.menuIDs.count) { i in
                    let mid = mbar.menuIDs[i]
                    let resolved = byID[mid]
                    TableNextRow()
                    TableNextColumn(); Text("\(i + 1)")
                    TableNextColumn(); Text("\(mid)")
                    TableNextColumn(); Text(resolved?.title ?? "(MENU #\(mid) not in fork)")
                    TableNextColumn(); Text(resolved.map { "\($0.items.count)" } ?? "—")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - Cursor ('CURS' / 'crsr') Preview with Hotspot Crosshair

    @UIBuilder static func renderCursor(
        width: Int,
        height: Int,
        pixelSize: Int,
        hotspot: MacPoint,
        invertedPixels: Int,
        state: ResourceViewerState
    ) -> Void {
        GenevaScope {
            Text("\(width) x \(height) px, \(pixelSize)-bit, Hotspot: (\(hotspot.h), \(hotspot.v))")
            if invertedPixels > 0 {
                Caption("\(invertedPixels) XOR-invert pixels (rendered semi-transparent dark)")
            }
        }
        Checkbox("Show Hotspot Crosshair", value: state.$showCursorHotspot)
        Spacing()

        if !state.primaryRGBA.isEmpty {
            let zoomScale: Float = 8.0
            let zoomW = Float(width) * zoomScale
            let zoomH = Float(height) * zoomScale
            let cursorRGBA = state.primaryRGBA
            let maskRGBA: [UInt8]? = {
                switch state.decodedResource {
                case .curs(let c): return c.maskRGBA
                case .crsr(let c): return c.monochromeFallback.maskRGBA
                default: return nil
                }
            }()
            let showHot = state.showCursorHotspot
            let hsX = Float(max(0, min(width - 1, Int(hotspot.h))))
            let hsY = Float(max(0, min(height - 1, Int(hotspot.v))))
            let crossCol = UI.colorU32(UI.platinumHighlightColor)

            // Zoomed 8x cursor preview on checkerboard (crisp pixel blocks + optional hotspot crosshair)
            Group {
                Caption("8x Preview")
                Canvas(width: zoomW, height: zoomH) { dl, rect in
                    ResEditCanvasStyle.drawCheckerboard(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY, cell: 8)
                    ResEditCanvasStyle.drawPixelGrid(dl: dl, rgba: cursorRGBA, width: width, height: height, originX: rect.minX, originY: rect.minY, scale: zoomScale)
                    if showHot {
                        let cx = (rect.minX + (hsX + 0.5) * zoomScale).rounded()
                        let cy = (rect.minY + (hsY + 0.5) * zoomScale).rounded()
                        dl.pointee.AddLine(ImVec2(rect.minX, cy), ImVec2(rect.maxX, cy), crossCol, 1.5)
                        dl.pointee.AddLine(ImVec2(cx, rect.minY), ImVec2(cx, rect.maxY), crossCol, 1.5)
                        dl.pointee.AddRect(
                            ImVec2(rect.minX + hsX * zoomScale, rect.minY + hsY * zoomScale),
                            ImVec2(rect.minX + (hsX + 1) * zoomScale, rect.minY + (hsY + 1) * zoomScale),
                            crossCol, 0, 0, 1.5
                        )
                    }
                    ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                }
            }

            SameLine(spacing: 18)

            // 1x Actual Size + 1-Bit Mask side-by-side (pixel-crisp)
            Group {
                Caption("1x Actual")
                Canvas(width: Float(width) + 12, height: Float(height) + 12) { dl, rect in
                    ResEditCanvasStyle.drawCheckerboard(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY, cell: 4)
                    ResEditCanvasStyle.drawPixelGrid(dl: dl, rgba: cursorRGBA, width: width, height: height, originX: rect.minX + 6, originY: rect.minY + 6, scale: 1.0)
                    ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                }

                if let maskRGBA {
                    Spacing()
                    Caption("1-Bit Mask (4x)")
                    Canvas(width: 64, height: 64) { dl, rect in
                        ResEditCanvasStyle.drawCheckerboard(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY, cell: 4)
                        ResEditCanvasStyle.drawPixelGrid(dl: dl, rgba: maskRGBA, width: 16, height: 16, originX: rect.minX, originY: rect.minY, scale: 4.0)
                        ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                    }
                }
            }
        }
    }

    // MARK: - Pattern ('PAT ' / 'ppat') Tiled Swatch Preview

    @UIBuilder static func renderPattern(
        tileWidth: Int,
        tileHeight: Int,
        pixelSize: Int,
        subtitle: String,
        state: ResourceViewerState
    ) -> Void {
        GenevaScope {
            Text("\(tileWidth) x \(tileHeight) px tile, \(pixelSize)-bit")
            Caption(subtitle)
        }
        Spacing()

        if !state.primaryRGBA.isEmpty {
            let tileRGBA = state.primaryRGBA
            let zoomScale = max(2.0, min(10.0, (80.0 / Float(max(1, max(tileWidth, tileHeight)))).rounded()))
            let zoomW = Float(tileWidth) * zoomScale
            let zoomH = Float(tileHeight) * zoomScale
            Group {
                Caption("Single Tile (\(Int(zoomScale))x)")
                Canvas(width: zoomW, height: zoomH) { dl, rect in
                    ResEditCanvasStyle.drawPixelGrid(dl: dl, rgba: tileRGBA, width: tileWidth, height: tileHeight, originX: rect.minX, originY: rect.minY, scale: zoomScale)
                    ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                }
            }

            if state.secondaryTextureID != ImTextureID_Invalid {
                let tiledTex = state.secondaryTextureID
                let tiledW = min(220, max(128, state.secondaryTextureSize.x))
                let tiledH = min(110, max(80, state.secondaryTextureSize.y))
                SameLine(spacing: 18)
                Group {
                    Caption("Tiled Swatch Preview")
                    Image(textureID: tiledTex, size: ImVec2(tiledW, tiledH))
                        .pixelArt()
                }
            }
        }
    }

    // MARK: - Color Icon ('cicn') & Icon Family ('ICN#'/'icl8'/'icl4'/'ics#'/'ics8'/'ics4')

    @UIBuilder static func renderIconAndMask(
        width: Int,
        height: Int,
        subtitle: String,
        state: ResourceViewerState
    ) -> Void {
        GenevaScope {
            Text("\(width) x \(height) px")
            Caption(subtitle)
        }
        Spacing()

        if state.primaryTextureID != ImTextureID_Invalid {
            let tex = state.primaryTextureID
            let w = Float(width)
            let h = Float(height)
            let zoomScale: Float = (width <= 16) ? 4.0 : 2.0
            let zw = w * zoomScale
            let zh = h * zoomScale

            Group {
                Caption("\(Int(zoomScale))x Preview")
                Canvas(width: zw + 8, height: zh + 8) { dl, rect in
                    ResEditCanvasStyle.drawCheckerboard(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY, cell: 6)
                    dl.pointee.AddImage(ImTextureRef(tex), ImVec2(rect.minX + 4, rect.minY + 4), ImVec2(rect.minX + 4 + zw, rect.minY + 4 + zh), ImVec2(0, 0), ImVec2(1, 1), 0xFFFFFFFF)
                    ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                }
            }

            SameLine(spacing: 16)

            Group {
                Caption("1x Actual")
                Canvas(width: w + 12, height: h + 12) { dl, rect in
                    ResEditCanvasStyle.drawCheckerboard(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY, cell: 4)
                    dl.pointee.AddImage(ImTextureRef(tex), ImVec2(rect.minX + 6, rect.minY + 6), ImVec2(rect.minX + 6 + w, rect.minY + 6 + h), ImVec2(0, 0), ImVec2(1, 1), 0xFFFFFFFF)
                    ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                }
            }

            if state.secondaryTextureID != ImTextureID_Invalid {
                let maskTex = state.secondaryTextureID
                SameLine(spacing: 16)
                Group {
                    Caption("1-Bit Mask (\(Int(zoomScale))x)")
                    Canvas(width: zw + 8, height: zh + 8) { dl, rect in
                        ResEditCanvasStyle.drawCheckerboard(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY, cell: 6)
                        dl.pointee.AddImage(ImTextureRef(maskTex), ImVec2(rect.minX + 4, rect.minY + 4), ImVec2(rect.minX + 4 + zw, rect.minY + 4 + zh), ImVec2(0, 0), ImVec2(1, 1), 0xFFFFFFFF)
                        ResEditCanvasStyle.drawWellBorder(dl: dl, minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY)
                    }
                }
            }
        }
    }

    // MARK: - Bitmap Font ('NFNT' / 'FONT') Preview

    @UIBuilder static func renderFont(_ font: MacFontResource, state: ResourceViewerState) -> Void {
        let _ = { state.refreshFontPreviewTextureIfNeeded(font: font) }()

        GenevaScope {
            Text("Characters \(font.firstChar)..\(font.lastChar) (\(font.definedGlyphCount) defined), \(font.bitDepth)-bit, \(font.isFixedWidth ? "Fixed-Width" : "Proportional")")
            Caption("Ascent: \(font.ascent) px, Descent: \(font.descent) px, Leading: \(font.leading) px, Max Width: \(font.widMax) px, Strike: \(font.strikeWidth) x \(font.fRectHeight) px")
        }
        Spacing()

        Text("Sample:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(-1)
        InputText("##nfnt_sample", text: state.$fontSampleText)

        Spacing()

        if state.primaryTextureID != ImTextureID_Invalid {
            let imgW = state.primaryTextureSize.x
            let imgH = state.primaryTextureSize.y
            ContentRegion { avail in
                let boxH = max(110, min(avail.y - 4, imgH + 16))
                Child("##nfnt_preview_scroll", size: ImVec2(-1, boxH),
                      childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                      windowFlags: ImGuiWindowFlags(ImGuiWindowFlags_HorizontalScrollbar.rawValue)) {
                    Image(textureID: state.primaryTextureID, size: ImVec2(imgW, imgH))
                        .pixelArt()
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            }
        }
    }

    // MARK: - Color Palette Swatch Grids ('clut' / 'pltt')

    @UIBuilder static func renderCLUT(_ clut: MacCLUTResource, state: ResourceViewerState) -> Void {
        GenevaScope {
            Text("\(clut.entries.count) colors, Seed: 0x\(clut.seed.hex(8)), Flags: 0x\(clut.flags.hex(4))")
        }
        let selIdx = max(0, min(state.selectedPaletteIndex, max(0, clut.entries.count - 1)))
        if !clut.entries.isEmpty {
            let entry = clut.entries[selIdx]
            let c = entry.color
            renderSelectedSwatchBar(
                indexLabel: "Index \(selIdx) (val \(entry.value))",
                color: c,
                extra: nil
            )
            Spacing()
            renderColorSwatchGrid(
                colors: clut.entries.map(\.color),
                selectedIndex: selIdx,
                onSelect: { state.selectedPaletteIndex = $0 }
            )
        }
    }

    @UIBuilder static func renderPLTT(_ pltt: MacPLTTResource, state: ResourceViewerState) -> Void {
        GenevaScope {
            Text("\(pltt.entries.count) palette entries")
        }
        let selIdx = max(0, min(state.selectedPaletteIndex, max(0, pltt.entries.count - 1)))
        if !pltt.entries.isEmpty {
            let entry = pltt.entries[selIdx]
            renderSelectedSwatchBar(
                indexLabel: "Entry #\(entry.index)",
                color: entry.color,
                extra: "\(entry.usageLabel), tol=\(entry.tolerance)"
            )
            Spacing()
            renderColorSwatchGrid(
                colors: pltt.entries.map(\.color),
                selectedIndex: selIdx,
                onSelect: { state.selectedPaletteIndex = $0 }
            )
        }
    }

    @UIBuilder private static func renderSelectedSwatchBar(
        indexLabel: String,
        color: MacRGBColor,
        extra: String?
    ) -> Void {
        let swatchU32 = IM_COL32(color.r, color.g, color.b, 255)
        let borderU32 = UI.platinumSwatchBorderU32
        Canvas(width: 24, height: 18) { dl, rect in
            dl.pointee.AddRectFilled(ImVec2(rect.minX, rect.minY + 1), ImVec2(rect.maxX, rect.maxY - 1), swatchU32, 0, 0)
            dl.pointee.AddRect(ImVec2(rect.minX, rect.minY + 1), ImVec2(rect.maxX, rect.maxY - 1), borderU32, 0, 0, 1.0)
        }
        SameLine(spacing: 8)
        GenevaScope {
            let base = "\(indexLabel), \(color.hexString), RGB(\(color.r), \(color.g), \(color.b)), QD16(0x\(color.red16.hex(4)), 0x\(color.green16.hex(4)), 0x\(color.blue16.hex(4)))"
            if let extra {
                Text("\(base), \(extra)")
            } else {
                Text(base)
            }
        }
    }

    @UIBuilder private static func renderColorSwatchGrid(
        colors: [MacRGBColor],
        selectedIndex: Int,
        onSelect: @escaping (Int) -> Void
    ) -> Void {
        ContentRegion { avail in
            let cell: Float = colors.count <= 32 ? 26 : 18
            let gap: Float = 2
            let step = cell + gap
            let cols = max(4, min(16, Int((max(120, avail.x - 16)) / step)))
            let rows = (colors.count + cols - 1) / cols
            let gridW = Float(cols) * step + gap
            let gridH = Float(rows) * step + gap
            let boxH = max(96, min(avail.y - 4, gridH + 12))

            Child("##palette_grid_scroll", size: ImVec2(-1, boxH),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                let borderCol = UI.platinumSwatchBorderU32
                let selCol = UI.colorU32(UI.platinumHighlightColor)
                let origin = UI.cursorScreenPos
                Canvas(width: gridW, height: gridH) { dl, rect in
                    for i in 0..<colors.count {
                        let r = i / cols
                        let c = i % cols
                        let x1 = rect.minX + gap + Float(c) * step
                        let y1 = rect.minY + gap + Float(r) * step
                        let x2 = x1 + cell
                        let y2 = y1 + cell
                        let col = colors[i]
                        dl.pointee.AddRectFilled(ImVec2(x1, y1), ImVec2(x2, y2), IM_COL32(col.r, col.g, col.b, 255), 0, 0)
                        if i == selectedIndex {
                            dl.pointee.AddRect(ImVec2(x1 - 1, y1 - 1), ImVec2(x2 + 1, y2 + 1), selCol, 0, 0, 2.0)
                        } else {
                            dl.pointee.AddRect(ImVec2(x1, y1), ImVec2(x2, y2), borderCol, 0, 0, 1.0)
                        }
                    }
                }
                // Overlay TapArea over the grid to pick swatches with occlusion safety
                SetCursorPos(ImVec2(0, 0))
                TapArea("##palette_hit", size: ImVec2(gridW, gridH))
                    .onTap {
                        let mp = UI.mousePos
                        let lx = mp.x - origin.x - gap
                        let ly = mp.y - origin.y - gap
                        let c = Int(lx / step)
                        let r = Int(ly / step)
                        if c >= 0 && c < cols && r >= 0 {
                            let idx = r * cols + c
                            if idx >= 0 && idx < colors.count {
                                onSelect(idx)
                            }
                        }
                    }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    // MARK: - Metadata & Strings ('vers', 'STR ', 'STR#', 'BNDL', 'FREF', 'SIZE', 'cfrg')

    @UIBuilder static func renderVers(_ vers: MacVersResource) -> Void {
        renderKeyValueTable(id: "##vers_table", rows: [
            ("Numeric Version", "\(vers.formattedNumericVersion) (\(vers.stageName))"),
            ("Raw BCD Bytes", "0x\(vers.majorBCD.hex(2)).0x\(vers.minorBugfixBCD.hex(2)) (stage 0x\(vers.stage.hex(2)), rev \(vers.nonReleaseRevision))"),
            ("Region", "\(vers.regionName) (\(vers.regionCode))"),
            ("Short Version", vers.shortVersion.isEmpty ? "—" : vers.shortVersion),
            ("Get Info String", vers.longVersion.isEmpty ? "—" : vers.longVersion),
        ])
    }

    @UIBuilder static func renderSTR(_ str: MacSTRResource) -> Void {
        renderKeyValueTable(id: "##str_table", rows: [
            ("Length", "\(str.text.count) characters"),
            ("Text", str.text.isEmpty ? "(empty)" : str.text),
        ])
    }

    @UIBuilder static func renderSTRList(_ list: MacSTRListResource) -> Void {
        Caption("\(list.strings.count) Pascal string\(list.strings.count == 1 ? "" : "s")")
        Spacing()
        ListFontScope {
            Table("##str_list_table", columns: 2, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("Index", flags: 0, initWidthOrWeight: 0.14)
                TableSetupColumn("String (MacRoman)", flags: 0, initWidthOrWeight: 0.86)
                TableHeadersRow()
                ForEachIndex(0..<list.strings.count) { i in
                    TableNextRow()
                    TableNextColumn(); Text("\(i + 1)")
                    TableNextColumn(); TextWrapped(list.strings[i])
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    @UIBuilder static func renderBNDL(_ bndl: MacBNDLResource) -> Void {
        renderKeyValueTable(id: "##bndl_hdr", rows: [
            ("Application Signature", "'\(bndl.signature)'"),
            ("Owner Resource ID", "\(bndl.ownerID)"),
            ("Mapped Types", "\(bndl.tables.count)"),
        ])
        Spacing()
        ListFontScope {
            Table("##bndl_map", columns: 3, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("Resource Type", flags: 0, initWidthOrWeight: 0.34)
                TableSetupColumn("Local ID", flags: 0, initWidthOrWeight: 0.33)
                TableSetupColumn("Actual Resource ID", flags: 0, initWidthOrWeight: 0.33)
                TableHeadersRow()
                ForEachIndex(0..<bndl.tables.count) { ti in
                    let tbl = bndl.tables[ti]
                    ForEachIndex(0..<tbl.mappings.count) { mi in
                        let pair = tbl.mappings[mi]
                        TableNextRow()
                        TableNextColumn(); Text("'\(tbl.resourceType)'")
                        TableNextColumn(); Text("\(pair.localID)")
                        TableNextColumn(); Text("\(pair.resourceID)")
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    @UIBuilder static func renderFREF(_ fref: MacFREFResource) -> Void {
        renderKeyValueTable(id: "##fref_table", rows: [
            ("HFS File Type", "'\(fref.fileType)'"),
            ("Local Icon ID", "\(fref.localIconID)"),
            ("Legacy Filename", fref.filename.isEmpty ? "(none)" : fref.filename),
        ])
    }

    @UIBuilder static func renderSIZE(_ size: MacSIZEResource) -> Void {
        renderKeyValueTable(id: "##size_mem", rows: [
            ("Preferred Memory", "\(Formatters.formatSize(Int64(size.preferredBytes))) (\(Formatters.formatNumber(Int64(size.preferredBytes))) bytes)"),
            ("Minimum Memory", "\(Formatters.formatSize(Int64(size.minimumBytes))) (\(Formatters.formatNumber(Int64(size.minimumBytes))) bytes)"),
            ("Flags Word", "0x\(size.flagsRaw.hex(4))"),
        ])
        Spacing()
        let rows = size.flagRows
        ListFontScope {
            Table("##size_flags", columns: 2, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("MultiFinder / Process Manager Flag", flags: 0, initWidthOrWeight: 0.78)
                TableSetupColumn("Value", flags: 0, initWidthOrWeight: 0.22)
                TableHeadersRow()
                ForEachIndex(0..<rows.count) { i in
                    TableNextRow()
                    TableNextColumn(); Text(rows[i].name)
                    TableNextColumn(); Text(rows[i].enabled ? "Enabled" : "Off")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    @UIBuilder static func renderCFRG(_ cfrg: MacCFRGResource) -> Void {
        Caption("Code Fragment Manager ('cfrg') v\(cfrg.version), \(cfrg.members.count) member\(cfrg.members.count == 1 ? "" : "s")")
        Spacing()
        ListFontScope {
            Table("##cfrg_table", columns: 5, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("Fragment Name", flags: 0, initWidthOrWeight: 0.24)
                TableSetupColumn("Architecture", flags: 0, initWidthOrWeight: 0.20)
                TableSetupColumn("Usage", flags: 0, initWidthOrWeight: 0.18)
                TableSetupColumn("Location", flags: 0, initWidthOrWeight: 0.26)
                TableSetupColumn("Version", flags: 0, initWidthOrWeight: 0.12)
                TableHeadersRow()
                ForEachIndex(0..<cfrg.members.count) { i in
                    let m = cfrg.members[i]
                    TableNextRow()
                    TableNextColumn(); Text(m.name.isEmpty ? "(unnamed)" : m.name)
                    TableNextColumn(); Text(m.architectureLabel)
                    TableNextColumn(); Text(m.usageLabel)
                    TableNextColumn(); Text(m.locationLabel)
                    TableNextColumn(); Text("0x\(m.currentVersion.hex(8))")
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - Motorola 68000 Disassembler View

    @UIBuilder static func renderDisassembly(
        _ disasm: Mac68KDisassembly,
        state: ResourceViewerState
    ) -> Void {
        GenevaScope {
            ForEachIndex(0..<disasm.headerLines.count) { i in
                if i == 0 {
                    Text(disasm.headerLines[i])
                } else {
                    Caption(disasm.headerLines[i])
                }
            }
            if !disasm.referencedTraps.isEmpty {
                let sample = disasm.referencedTraps.prefix(8).joined(separator: ", ")
                let more = disasm.referencedTraps.count > 8 ? " (+\(disasm.referencedTraps.count - 8) more)" : ""
                Caption("A-Line Traps (\(disasm.referencedTraps.count)): \(sample)\(more)")
            }
        }
        Spacing()

        Text("Filter:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(220)
        InputText("##disasm_filter", text: state.$disasmFilterText)
        if !state.disasmFilterText.isEmpty {
            SameLine(spacing: 6)
            Button("Clear") {
                state.disasmFilterText = ""
            }
        }
        SameLine(spacing: 10)
        Caption("\(disasm.instructions.count) instructions\(disasm.wasTruncated ? " (capped)" : "")")
            .alignTextToFramePadding()

        Spacing()

        let needle = state.disasmFilterText.lowercased()
        let filtered: [Mac68KDisassembly.Instruction] = if needle.isEmpty {
            disasm.instructions
        } else {
            disasm.instructions.filter { ins in
                ins.mnemonic.lowercased().contains(needle)
                    || ins.operands.lowercased().contains(needle)
                    || (ins.comment?.lowercased().contains(needle) ?? false)
                    || (ins.label?.lowercased().contains(needle) ?? false)
                    || ins.offset.hex(6).lowercased().contains(needle)
            }
        }

        // Flush scrollable Platinum data-browser table (zero outer wrapper padding,
        // single crisp sunken border, sticky header row, no blank label rows).
        let disasmTableFlags = ImGuiTableFlags(
            PlatinumForm.tableFlags |
            Int32(ImGuiTableFlags_SizingStretchProp.rawValue)
        )

        ContentRegion { avail in
            let listH = max(120, avail.y)
            MonospaceScope {
                Table("##disasm_table", columns: 4, flags: disasmTableFlags, outerSize: ImVec2(avail.x, listH)) {
                    TableSetupColumn("Offset", flags: 0, initWidthOrWeight: 0.11)
                    TableSetupColumn("Bytes", flags: 0, initWidthOrWeight: 0.21)
                    TableSetupColumn("Instruction", flags: 0, initWidthOrWeight: 0.39)
                    TableSetupColumn("Comment / Mac Trap", flags: 0, initWidthOrWeight: 0.29)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<filtered.count) { i in
                        let ins = filtered[i]
                        TableNextRow()
                        TableNextColumn(); Text(ins.offset.hex(6))
                        TableNextColumn(); Text(ins.hexWords)
                        TableNextColumn()
                        if ins.operands.isEmpty {
                            Text(ins.mnemonic)
                        } else {
                            Text("\(ins.mnemonic)  \(ins.operands)")
                        }
                        TableNextColumn()
                        let annotation: String = {
                            switch (ins.label, ins.comment) {
                            case (let lbl?, let c?) where !c.isEmpty:
                                return "; \(lbl), \(c)"
                            case (let lbl?, _):
                                return "; \(lbl)"
                            case (nil, let c?) where !c.isEmpty:
                                return "; \(c)"
                            default:
                                return ""
                            }
                        }()
                        Text(annotation)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }
        }
    }

    // MARK: - Key-Value Table Helper

    @UIBuilder static func renderKeyValueTable(id: String, rows: [(String, String)]) -> Void {
        ListFontScope {
            Table(id, columns: 2, flags: ResEditCanvasStyle.standardTableFlags) {
                TableSetupColumn("Property", flags: 0, initWidthOrWeight: 0.32)
                TableSetupColumn("Value", flags: 0, initWidthOrWeight: 0.68)
                TableHeadersRow()
                ForEachIndex(0..<rows.count) { i in
                    TableNextRow()
                    TableNextColumn(); Text(rows[i].0)
                    TableNextColumn(); TextWrapped(rows[i].1)
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }
}

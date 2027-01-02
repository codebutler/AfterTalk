// MacResourceSummary.swift
// ClassicMacArchives
//
// Unified pure-Swift Classic Mac resource decoding, text formatting, hex dumping,
// and PNG/WAV export facade shared by AfterTalkGUI, AfterTalkCLI, and AfterTalkMCP.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import ClassicMacFormats
import Utilities

/// Unified decoded representation of a Classic Mac OS resource fork entry, produced by
/// ``MacResourceDecoder/decode(type:id:data:allResources:pairedDataFork:)``.
public enum DecodedMacResource: Sendable {
    case dlog(MacDLOGResource, ditl: MacDITLResource?)
    case ditl(MacDITLResource)
    case alrt(MacALRTResource, ditl: MacDITLResource?)
    case wind(MacWINDResource)
    case menu(MacMENUResource)
    /// The menus by resource ID, which is what the menu bar lists. The ID inside a `'MENU'` can be another one.
    case mbar(MacMBARResource, menus: [Int16: MacMENUResource])
    case curs(MacCURSResource)
    case crsr(MacCrsrResource)
    case pat(MacPATResource)
    case ppat(MacPpatResource)
    case cicn(MacCicnResource)
    case icon(MacIconParser.MacIcon, maskRGBA: [UInt8]?)
    case font(MacFontResource)
    case clut(MacCLUTResource)
    case pltt(MacPLTTResource)
    case vers(MacVersResource)
    case str(MacSTRResource)
    case strList(MacSTRListResource)
    case bndl(MacBNDLResource)
    case fref(MacFREFResource)
    case size(MacSIZEResource)
    case cfrg(MacCFRGResource)
    case code68k(Mac68KDisassembly)
    case pict(DecodedPICT)
    case sound(DecodedMacSound)
    case styledText(records: [MacStyleRecord], document: DecodedMacStyledText?)
    case plainText(String)
}

/// Shared pure-Swift Classic Mac resource decoding, formatting, and export facade.
///
/// Centralizes ResEdit structured decoding, 68K disassembly, hex dumping, and PNG/WAV export
/// inside `Utilities` so `AfterTalkGUI`, `AfterTalkCLI`, and `AfterTalkMCP` remain thin adapters
/// over a single spec-compliant implementation.
public enum MacResourceDecoder {
    /// Decodes a single Classic Mac resource into its structured ``DecodedMacResource`` representation.
    ///
    /// - Parameters:
    ///   - type: 4-character resource type code (e.g. `"DLOG"`, `"CODE"`, `"cicn"`, `"vers"`).
    ///   - id: Signed 16-bit resource ID.
    ///   - data: Raw (decompressed) resource payload bytes.
    ///   - allResources: Optional sibling resources in the same fork used to resolve cross-references
    ///     (`DLOG`/`ALRT` -> `DITL`, `MBAR` -> `MENU`, `icl8`/`icl4`/`ics8`/`ics4` -> `ICN#`/`ics#` mask,
    ///     `styl` <-> `TEXT`).
    ///   - pairedDataFork: Optional file data fork used to pair SimpleText `'styl'` resources.
    /// - Returns: A decoded ``DecodedMacResource``, or `nil` for unknown/unstructured binary types.
    public static func decode(
        type: String,
        id: Int16,
        data: Data,
        allResources: [ResourceFork.Resource] = [],
        pairedDataFork: Data? = nil
    ) -> DecodedMacResource? {
        switch type {
        case "DLOG":
            guard let dlog = MacDLOGResource.decode(data) else { return nil }
            let paired = allResources
                .first { $0.type.stringValue == "DITL" && $0.id == dlog.ditlID }
                .flatMap { MacDITLResource.decode($0.data) }
            return .dlog(dlog, ditl: paired)

        case "DITL":
            return MacDITLResource.decode(data).map { .ditl($0) }

        case "ALRT":
            guard let alrt = MacALRTResource.decode(data) else { return nil }
            let paired = allResources
                .first { $0.type.stringValue == "DITL" && $0.id == alrt.ditlID }
                .flatMap { MacDITLResource.decode($0.data) }
            return .alrt(alrt, ditl: paired)

        case "WIND":
            return MacWINDResource.decode(data).map { .wind($0) }

        case "MENU":
            return MacMENUResource.decode(data).map { .menu($0) }

        case "MBAR":
            guard let mbar = MacMBARResource.decode(data) else { return nil }
            var menus: [Int16: MacMENUResource] = [:]
            for menuID in mbar.menuIDs {
                menus[menuID] = allResources
                    .first { $0.type.stringValue == "MENU" && $0.id == menuID }
                    .flatMap { MacMENUResource.decode($0.data) }
            }
            return .mbar(mbar, menus: menus)

        case "CURS":
            return MacCURSResource.decode(data).map { .curs($0) }

        case "crsr":
            return MacCrsrResource.decode(data).map { .crsr($0) }

        case "PAT ":
            return MacPATResource.decode(data).map { .pat($0) }

        case "ppat":
            return MacPpatResource.decode(data).map { .ppat($0) }

        case "cicn":
            return MacCicnResource.decode(data).map { .cicn($0) }

        case "ICN#", "icl8", "icl4", "ics#", "ics8", "ics4":
            let maskType = type.hasPrefix("ics") ? "ics#" : "ICN#"
            let maskSource: Data? = (type == maskType)
                ? data
                : allResources.first { $0.type.stringValue == maskType && $0.id == id }?.data
            let maskDataForIcon = (type == maskType) ? nil : maskSource
            guard let icon = MacIconParser.parseIcon(data: data, type: type, maskData: maskDataForIcon) else {
                return nil
            }
            let maskRGBA = maskSource.flatMap { MacIconMaskDecoder.decodeMaskRGBA(from: $0, type: maskType)?.rgba }
            return .icon(icon, maskRGBA: maskRGBA)

        case "NFNT", "FONT":
            return MacFontResource.decode(data).map { .font($0) }

        case "clut":
            return MacCLUTResource.decode(data).map { .clut($0) }

        case "pltt":
            return MacPLTTResource.decode(data).map { .pltt($0) }

        case "vers":
            return MacVersResource.decode(data).map { .vers($0) }

        case "STR ":
            return MacSTRResource.decode(data).map { .str($0) }

        case "STR#":
            return MacSTRListResource.decode(data).map { .strList($0) }

        case "BNDL":
            return MacBNDLResource.decode(data).map { .bndl($0) }

        case "FREF":
            return MacFREFResource.decode(data).map { .fref($0) }

        case "SIZE":
            return MacSIZEResource.decode(data).map { .size($0) }

        case "cfrg":
            return MacCFRGResource.decode(data).map { .cfrg($0) }

        case "PICT":
            return MacPICTDecoder.decode(data, hasFileHeader: false).map { .pict($0) }

        case "snd ":
            return MacSoundDecoder.decode(data).map { .sound($0) }

        case "styl":
            guard let records = MacStyledTextDecoder.parseStyleRecords(data) else { return nil }
            let textData: Data?
            if let df = pairedDataFork, !df.isEmpty {
                textData = df
            } else {
                let candidates = allResources.filter { $0.type.stringValue == "TEXT" }
                textData = (candidates.first { $0.id == id } ?? (candidates.count == 1 ? candidates.first : nil))?.data
            }
            let doc = textData.flatMap { MacStyledTextDecoder.decode(textData: $0, stylData: data) }
            return .styledText(records: records, document: doc)

        case "TEXT":
            if let stylRes = allResources.first(where: { $0.type.stringValue == "styl" && $0.id == id }),
               let styled = MacStyledTextDecoder.decode(textData: data, stylData: stylRes.data) {
                return .styledText(records: styled.styleRecords, document: styled)
            }
            let raw = MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
            return .plainText(MacResStringHelper.normalizeLineEndings(raw))

        default:
            if Mac68KDisassembler.isCodeResourceType(type) {
                return .code68k(Mac68KDisassembler.disassemble(data, resourceType: type, resourceID: id))
            }
            return nil
        }
    }

    /// Exports a visual resource as pure-Swift PNG bytes (`PICT`, `ICN#`/`icl8`/`icl4`/`ics#`/`ics8`/`ics4`,
    /// `cicn`, `CURS`, `crsr`, `PAT `, `ppat`, `NFNT`/`FONT`), or returns `nil` if non-visual.
    public static func exportPNG(
        type: String,
        id: Int16,
        data: Data,
        allResources: [ResourceFork.Resource] = []
    ) -> Data? {
        guard let decoded = decode(type: type, id: id, data: data, allResources: allResources) else {
            return nil
        }
        return exportPNG(for: decoded)
    }

    /// Exports an already-decoded visual resource as pure-Swift PNG bytes.
    public static func exportPNG(for decoded: DecodedMacResource) -> Data? {
        switch decoded {
        case .pict(let pict):
            return MacIconParser.encodePNG(rgba: Data(pict.rgba), width: pict.width, height: pict.height)
        case .icon(let icon, _):
            return MacIconParser.encodePNG(rgba: icon.rgba, width: icon.width, height: icon.height)
        case .cicn(let cicn):
            return cicn.toPNG()
        case .curs(let curs):
            return curs.toPNG()
        case .crsr(let crsr):
            return crsr.toPNG()
        case .pat(let pat):
            return pat.toPNG()
        case .ppat(let ppat):
            return ppat.toPNG()
        case .font(let font):
            return font.toPNG()
        default:
            return nil
        }
    }

    /// Formats a ``DecodedMacResource`` as clean human-readable text (for CLI stdout, Copy, and `.txt`/`.s` export).
    public static func formatText(for decoded: DecodedMacResource) -> String {
        switch decoded {
        case .dlog(let dlog, let ditl):
            var lines = [
                "Dialog Template ('DLOG')",
                "  Title:       \(dlog.title.isEmpty ? "(untitled)" : dlog.title)",
                "  Bounds:      \(dlog.bounds.description)",
                "  Window Proc: \(dlog.procName)",
                "  DITL ID:     \(dlog.ditlID)",
                "  Visible:     \(dlog.isVisible ? "Yes" : "No")   Close Box: \(dlog.hasGoAway ? "Yes" : "No")   RefCon: 0x\(dlog.refCon.hex(8))",
            ]
            if let pos = dlog.positioningLabel {
                lines.append("  Positioning: \(pos)")
            }
            if let ditl {
                lines.append("  Items (\(ditl.items.count)):")
                for item in ditl.items {
                    let en = item.isEnabled ? "enabled" : "disabled"
                    lines.append("    [\(item.index)] \(item.summary)  \(item.bounds.description) (\(en))")
                }
            }
            return lines.joined(separator: "\n")

        case .ditl(let ditl):
            var lines = ["Dialog Item List ('DITL') — \(ditl.items.count) items"]
            for item in ditl.items {
                let en = item.isEnabled ? "enabled" : "disabled"
                lines.append("  [\(item.index)] \(item.summary)  \(item.bounds.description) (\(en))")
            }
            return lines.joined(separator: "\n")

        case .alrt(let alrt, let ditl):
            var lines = [
                "Alert Template ('ALRT')",
                "  Bounds:      \(alrt.bounds.description)",
                "  DITL ID:     \(alrt.ditlID)",
                "  Stages Word: 0x\(alrt.stagesRaw.hex(4))",
            ]
            if let pos = alrt.positioningLabel {
                lines.append("  Positioning: \(pos)")
            }
            for s in alrt.stages {
                let defBtn = s.boldOutlineCancel ? "Cancel (2)" : "OK (1)"
                lines.append("    Stage \(s.stageNumber): default=\(defBtn), visible=\(s.drawAlert ? "yes" : "no"), beeps=\(s.soundCount)")
            }
            if let ditl {
                lines.append("  Items (\(ditl.items.count)):")
                for item in ditl.items {
                    lines.append("    [\(item.index)] \(item.summary)  \(item.bounds.description)")
                }
            }
            return lines.joined(separator: "\n")

        case .wind(let wind):
            var lines = [
                "Window Template ('WIND')",
                "  Title:       \(wind.title.isEmpty ? "(untitled)" : wind.title)",
                "  Bounds:      \(wind.bounds.description)",
                "  Window Proc: \(wind.procName)",
                "  Visible:     \(wind.isVisible ? "Yes" : "No")   Close Box: \(wind.hasGoAway ? "Yes" : "No")   RefCon: 0x\(wind.refCon.hex(8))",
            ]
            if let pos = wind.positioningLabel {
                lines.append("  Positioning: \(pos)")
            }
            return lines.joined(separator: "\n")

        case .menu(let menu):
            var lines = [
                "Menu ('MENU' #\(menu.menuID)) — \"\(menu.title)\" (\(menu.isMenuEnabled ? "enabled" : "disabled"), procID=\(menu.procID))",
            ]
            for item in menu.items {
                if item.isSeparator {
                    lines.append("  [\(item.index)] --------")
                } else {
                    var extras: [String] = []
                    if let key = item.keyEquivalent { extras.append("Cmd-\(key)") }
                    if let sub = item.submenuID { extras.append("Submenu #\(sub)") }
                    if let mk = item.markChar { extras.append("Mark:\(mk)") }
                    if item.styleFlags != 0 { extras.append(item.styleLabel) }
                    if !item.isEnabled { extras.append("disabled") }
                    let suffix = extras.isEmpty ? "" : "  [\(extras.joined(separator: ", "))]"
                    lines.append("  [\(item.index)] \(item.title)\(suffix)")
                }
            }
            return lines.joined(separator: "\n")

        case .mbar(let mbar, let menus):
            var lines = ["Menu Bar ('MBAR') — \(mbar.menuIDs.count) menus"]
            for (idx, mid) in mbar.menuIDs.enumerated() {
                if let m = menus[mid] {
                    lines.append("  [\(idx + 1)] MENU #\(mid): \"\(m.title)\" (\(m.items.count) items)")
                } else {
                    lines.append("  [\(idx + 1)] MENU #\(mid)")
                }
            }
            return lines.joined(separator: "\n")

        case .curs(let c):
            return "Monochrome Cursor ('CURS'): \(c.width)x\(c.height) 1-bit + mask, hotspot=(\(c.hotspot.h), \(c.hotspot.v))\(c.invertedPixelCount > 0 ? ", \(c.invertedPixelCount) XOR pixels" : "")"

        case .crsr(let c):
            return "Color Cursor ('crsr'): \(c.width)x\(c.height) \(c.pixelSize)-bit (type 0x\(c.cursorType.hex(4))), hotspot=(\(c.hotspot.h), \(c.hotspot.v))"

        case .pat(let p):
            let hexRows = p.rows.map { $0.hex(2) }.joined(separator: " ")
            return "QuickDraw Pattern ('PAT '): 8x8 1-bit [\(hexRows)]"

        case .ppat(let p):
            return "Color Pixel Pattern ('ppat'): \(p.width)x\(p.height) \(p.pixelSize)-bit (type \(p.patternType), \(p.colorTable?.entries.count ?? 0) colors)"

        case .cicn(let c):
            return "Color Icon ('cicn'): \(c.width)x\(c.height) \(c.pixelSize)-bit + 1-bit mask (\(c.colorTable?.entries.count ?? 0) colors)"

        case .icon(let icon, let mask):
            return "Classic Mac Icon: \(icon.width)x\(icon.height) px\(mask != nil ? " (with 1-bit mask)" : "")"

        case .font(let f):
            return [
                "Bitmap Font ('NFNT'/'FONT')",
                "  Characters: \(f.firstChar)..\(f.lastChar) (\(f.definedGlyphCount) defined glyphs)",
                "  Metrics:    ascent=\(f.ascent), descent=\(f.descent), leading=\(f.leading), widMax=\(f.widMax), kernMax=\(f.kernMax)",
                "  Strike:     \(f.strikeWidth)x\(f.fRectHeight) px (\(f.bitDepth)-bit, \(f.isFixedWidth ? "fixed-width" : "proportional"))",
            ].joined(separator: "\n")

        case .clut(let ct):
            var lines = ["Color Lookup Table ('clut') — \(ct.entries.count) colors (seed=0x\(ct.seed.hex(8)), flags=0x\(ct.flags.hex(4)))"]
            for (idx, e) in ct.entries.prefix(64).enumerated() {
                lines.append("  [\(idx)] val=\(e.value)  \(e.color.hexString)  RGB16(0x\(e.color.red16.hex(4)), 0x\(e.color.green16.hex(4)), 0x\(e.color.blue16.hex(4)))")
            }
            if ct.entries.count > 64 {
                lines.append("  ... \(ct.entries.count - 64) more entries ...")
            }
            return lines.joined(separator: "\n")

        case .pltt(let pl):
            var lines = ["Palette ('pltt') — \(pl.entries.count) colors"]
            for e in pl.entries.prefix(64) {
                lines.append("  [\(e.index)] \(e.color.hexString)  \(e.usageLabel)  tolerance=\(e.tolerance)")
            }
            if pl.entries.count > 64 {
                lines.append("  ... \(pl.entries.count - 64) more entries ...")
            }
            return lines.joined(separator: "\n")

        case .vers(let v):
            var lines = [
                "Version ('vers')",
                "  Numeric:       \(v.formattedNumericVersion) (\(v.stageName), BCD 0x\(v.majorBCD.hex(2)).0x\(v.minorBugfixBCD.hex(2)))",
                "  Region:        \(v.regionName) (\(v.regionCode))",
            ]
            if !v.shortVersion.isEmpty { lines.append("  Short Version: \(v.shortVersion)") }
            if !v.longVersion.isEmpty { lines.append("  Get Info:      \(v.longVersion)") }
            return lines.joined(separator: "\n")

        case .str(let s):
            return s.text

        case .strList(let list):
            return list.strings.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n")

        case .bndl(let b):
            var lines = ["Bundle ('BNDL') — signature '\(b.signature)', owner ID \(b.ownerID)"]
            for tbl in b.tables {
                let pairs = tbl.mappings.map { "local \($0.localID) -> res #\($0.resourceID)" }.joined(separator: ", ")
                lines.append("  '\(tbl.resourceType)': \(pairs)")
            }
            return lines.joined(separator: "\n")

        case .fref(let f):
            var out = "File Reference ('FREF'): type '\(f.fileType)', local icon ID \(f.localIconID)"
            if !f.filename.isEmpty { out += ", filename \"\(f.filename)\"" }
            return out

        case .size(let s):
            var lines = [
                "Application Size ('SIZE')",
                "  Preferred Memory: \(s.preferredBytes) bytes (\(s.preferredBytes / 1024) KB)",
                "  Minimum Memory:   \(s.minimumBytes) bytes (\(s.minimumBytes / 1024) KB)",
                "  Flags Word:       0x\(s.flagsRaw.hex(4))",
            ]
            for row in s.flagRows where row.enabled {
                lines.append("    [x] \(row.name)")
            }
            return lines.joined(separator: "\n")

        case .cfrg(let c):
            var lines = ["Code Fragment ('cfrg' v\(c.version)) — \(c.members.count) member(s)"]
            for (idx, m) in c.members.enumerated() {
                lines.append("  [\(idx + 1)] \"\(m.name)\" — \(m.architectureLabel), \(m.usageLabel), \(m.locationLabel)")
            }
            return lines.joined(separator: "\n")

        case .code68k(let disasm):
            return disasm.formattedAssembly()

        case .pict(let p):
            let ver = p.isExtendedV2 ? "v2 Extended" : "v\(p.version)"
            var lines = ["QuickDraw PICT \(ver): \(p.width)x\(p.height) px (\(p.opcodeCount) opcodes)"]
            if let emb = p.embeddedImageFormat {
                lines.append("  Embedded: \(emb) (\(p.embeddedImageData?.count ?? 0) bytes)")
            }
            if !p.extractedText.isEmpty {
                lines.append("  Extracted Text:")
                for t in p.extractedText { lines.append("    \(t)") }
            }
            return lines.joined(separator: "\n")

        case .sound(let s):
            return [
                "Sound ('snd ' Format \(s.format), \(s.headerKind.rawValue)): \(s.encoding)",
                "  Sample Rate: \(s.sampleRate.fixed(1)) Hz   Channels: \(s.channels)   Bits: \(s.bitsPerSample)",
                "  Frames:      \(s.frameCount)   Duration: \(s.duration.fixed(3)) s",
            ].joined(separator: "\n")

        case .styledText(let records, let doc):
            if let doc {
                return doc.plainText
            }
            return records.enumerated().map { idx, rec in
                "[\(idx)] offset=\(rec.startChar) \(rec.fontName) \(rec.fontSize)pt \(rec.face.label) \(rec.color.hexString)"
            }.joined(separator: "\n")

        case .plainText(let text):
            return text
        }
    }

    /// Formats `data` as a classic 16-byte-per-row hex + ASCII dump in pure Swift (WASI-safe,
    /// zero `String(format:)` or `NSString` dependency).
    public static func formatHexDump(_ data: Data, limit: Int = 8192) -> String {
        let displaySize = min(data.count, limit)
        var lines: [String] = []
        lines.reserveCapacity((displaySize + 15) / 16)

        var offset = 0
        while offset < displaySize {
            let lineEnd = min(offset + 16, displaySize)
            var line = "\(offset.hex(4)): "
            for i in 0..<16 {
                let pos = offset + i
                if pos < lineEnd, let b = data.byte(at: pos) {
                    line += "\(b.hex(2)) "
                } else {
                    line += "   "
                }
                if i == 7 { line += " " }
            }
            line += " "
            for pos in offset..<lineEnd {
                let b = data.byte(at: pos) ?? 0
                if b >= 0x20 && b <= 0x7E {
                    line.append(Character(UnicodeScalar(b)))
                } else {
                    line.append(".")
                }
            }
            lines.append(line)
            offset += 16
        }
        return lines.joined(separator: "\n")
    }
}

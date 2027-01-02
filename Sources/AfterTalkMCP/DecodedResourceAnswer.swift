// DecodedResourceAnswer.swift
// AfterTalkMCP

#if !os(WASI)
import ClassicMacArchives
import Foundation
import MCP
import ClassicMacFormats
import Utilities

/// What `mac_read_resource` answers about a resource that could be decoded: its parts as JSON, and its picture or
/// sound if it has one.
struct DecodedResourceAnswer {
    private(set) var fields: [String: Value] = [:]
    private(set) var media: [Tool.Content] = []

    /// - Parameter type: The resource's four-character type, which some answers repeat.
    init(_ resource: DecodedMacResource, type: String) {
        switch resource {
        case .dlog(let dlog, let ditl):
            set("DLOG", "dlog", dlog)
            if let ditl { fields["ditl"] = MCPValueCodec.encodeValue(ditl) }
            addFormattedText(resource)
        case .ditl(let ditl):
            set("DITL", "ditl", ditl)
            addFormattedText(resource)
        case .alrt(let alrt, let ditl):
            set("ALRT", "alrt", alrt)
            if let ditl { fields["ditl"] = MCPValueCodec.encodeValue(ditl) }
            addFormattedText(resource)
        case .wind(let wind):
            set("WIND", "wind", wind)
            addFormattedText(resource)
        case .menu(let menu):
            set("MENU", "menu", menu)
            addFormattedText(resource)
        case .mbar(let mbar, let menus):
            set("MBAR", "mbar", mbar)
            fields["menus"] = MCPValueCodec.encodeValue(mbar.menuIDs.compactMap { menus[$0] })
            addFormattedText(resource)

        case .bndl(let bndl): set("BNDL", "bndl", bndl)
        case .fref(let fref): set("FREF", "fref", fref)
        case .cfrg(let cfrg): set("cfrg", "cfrg", cfrg)
        case .clut(let clut): set("clut", "clut", clut)
        case .pltt(let pltt): set("pltt", "pltt", pltt)

        case .str(let str): set("STR", "text", str.text)
        case .strList(let list): set("STR#", "strings", list.strings)
        case .plainText(let text): set("TEXT", "text", text)
        case .styledText(let records, let document): addStyledText(resource, records: records, document: document)

        case .pict(let pict):
            addPicture("PICT", width: pict.width, height: pict.height, png: MacResourceDecoder.exportPNG(for: resource))
            fields["version"] = .int(pict.version)
            fields["extracted_text"] = .array(pict.extractedText.map { .string($0) })
        case .icon(let icon, let mask):
            addPicture(type, width: icon.width, height: icon.height, png: MacResourceDecoder.exportPNG(for: resource))
            fields["has_mask"] = .bool(mask != nil)
        case .curs(let curs):
            addPicture("CURS", width: curs.width, height: curs.height, png: curs.toPNG())
            fields["hotspot"] = MCPValueCodec.encodeValue(curs.hotspot)
        case .crsr(let crsr):
            addPicture("crsr", width: crsr.width, height: crsr.height, png: crsr.toPNG())
            fields["pixel_size"] = .int(crsr.pixelSize)
            fields["hotspot"] = MCPValueCodec.encodeValue(crsr.hotspot)
        case .pat(let pat):
            addPicture("PAT ", width: 8, height: 8, png: pat.toPNG())
            fields["rows_hex"] = .string(pat.rows.map { $0.hex(2) }.joined(separator: " "))
        case .ppat(let ppat):
            addPicture("ppat", width: ppat.width, height: ppat.height, png: ppat.toPNG())
            fields["pixel_size"] = .int(ppat.pixelSize)
        case .cicn(let cicn):
            addPicture("cicn", width: cicn.width, height: cicn.height, png: cicn.toPNG())
            fields["pixel_size"] = .int(cicn.pixelSize)

        case .sound(let sound): addSound(sound)
        case .font(let font): addFont(font, type: type)
        case .size(let size): addSize(size)
        case .vers(let vers): addVersion(vers)
        case .code68k(let code): addCode(code)
        }
    }

    /// The answer for a disassembled 68000 program.
    init(code: Mac68KDisassembly) {
        addCode(code)
    }

    private mutating func addCode(_ disasm: Mac68KDisassembly) {
        fields["decoded_kind"] = .string("code68k")
        fields["code_start_offset"] = .int(disasm.codeStartOffset)
        fields["instruction_count"] = .int(disasm.instructions.count)
        fields["header_lines"] = .array(disasm.headerLines.map { .string($0) })
        fields["referenced_traps"] = .array(disasm.referencedTraps.map { .string($0) })
        fields["assembly"] = .string(disasm.formattedAssembly())
    }

    /// Sets the kind of resource and the one field that holds all of it.
    private mutating func set(_ kind: String, _ key: String, _ value: some Encodable) {
        fields["decoded_kind"] = .string(kind)
        fields[key] = MCPValueCodec.encodeValue(value)
    }

    private mutating func addFormattedText(_ resource: DecodedMacResource) {
        fields["formatted_text"] = .string(MacResourceDecoder.formatText(for: resource))
    }

    private mutating func addPicture(_ kind: String, width: Int, height: Int, png: Data?) {
        fields["decoded_kind"] = .string(kind)
        fields["width"] = .int(width)
        fields["height"] = .int(height)
        if let png { media.append(.image(png, mimeType: "image/png")) }
    }

    private mutating func addStyledText(
        _ resource: DecodedMacResource,
        records: [MacStyleRecord],
        document: DecodedMacStyledText?
    ) {
        fields["decoded_kind"] = .string("styl")
        if let styled = document {
            fields["plain_text"] = .string(styled.plainText)
            fields["runs"] = .array(styled.runs.map { run in
                .object([
                    "text": .string(run.text),
                    "font": .string(run.style.fontName),
                    "size": .int(Int(run.style.fontSize)),
                    "bold": .bool(run.style.face.contains(.bold)),
                    "italic": .bool(run.style.face.contains(.italic)),
                    "underline": .bool(run.style.face.contains(.underline)),
                ])
            })
        } else {
            fields["style_records"] = .int(records.count)
            addFormattedText(resource)
        }
    }

    private mutating func addSound(_ snd: DecodedMacSound) {
        let wav = snd.wavData()
        let durationSec = Double(snd.frameCount) / max(1.0, snd.sampleRate)
        fields["decoded_kind"] = .string("snd")
        fields["sample_rate_hz"] = .double(snd.sampleRate)
        fields["channels"] = .int(snd.channels)
        fields["duration_seconds"] = .double(durationSec)
        fields["wav_bytes"] = .int(wav.count)
        media.append(.audio(wav, mimeType: "audio/wav"))
    }

    private mutating func addFont(_ font: MacFontResource, type: String) {
        fields["decoded_kind"] = .string(type)
        fields["first_char"] = .int(font.firstChar)
        fields["last_char"] = .int(font.lastChar)
        fields["defined_glyphs"] = .int(font.definedGlyphCount)
        fields["ascent"] = .int(font.ascent)
        fields["descent"] = .int(font.descent)
        fields["leading"] = .int(font.leading)
        fields["wid_max"] = .int(font.widMax)
        fields["f_rect_height"] = .int(font.fRectHeight)
        if let png = font.toPNG() { media.append(.image(png, mimeType: "image/png")) }
    }

    private mutating func addSize(_ size: MacSIZEResource) {
        fields["decoded_kind"] = .string("SIZE")
        fields["flags_raw"] = .int(Int(size.flagsRaw))
        fields["preferred_bytes"] = .int(Int(size.preferredBytes))
        fields["minimum_bytes"] = .int(Int(size.minimumBytes))
        fields["accept_suspend_resume_events"] = .bool(size.acceptSuspendResumeEvents)
        fields["can_background"] = .bool(size.canBackground)
        fields["does_activate_on_fg_switch"] = .bool(size.doesActivateOnFGSwitch)
        fields["only_background"] = .bool(size.onlyBackground)
        fields["get_front_clicks"] = .bool(size.getFrontClicks)
        fields["accept_died_events"] = .bool(size.acceptAppDiedEvents)
        fields["is_32bit_compatible"] = .bool(size.is32BitCompatible)
        fields["is_high_level_event_aware"] = .bool(size.isHighLevelEventAware)
        fields["local_and_remote_hl_events"] = .bool(size.localAndRemoteHLEvents)
        fields["is_stationery_aware"] = .bool(size.isStationeryAware)
        fields["use_text_edit_services"] = .bool(size.useTextEditServices)
        fields["is_display_manager_aware"] = .bool(size.isDisplayManagerAware)
    }

    private mutating func addVersion(_ vers: MacVersResource) {
        fields["decoded_kind"] = .string("vers")
        fields["major_bcd"] = .int(Int(vers.majorBCD))
        fields["minor_bcd"] = .int(Int(vers.minorBugfixBCD))
        fields["numeric_version"] = .string(vers.formattedNumericVersion)
        fields["stage"] = .string(vers.stageName)
        fields["region_code"] = .int(Int(vers.regionCode))
        fields["region_name"] = .string(vers.regionName)
        fields["short_version"] = .string(vers.shortVersion)
        fields["long_version"] = .string(vers.longVersion)
    }
}
#endif

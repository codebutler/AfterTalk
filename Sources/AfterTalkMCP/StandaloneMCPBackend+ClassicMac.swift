// StandaloneMCPBackend+ClassicMac.swift
// AfterTalkMCP
//
// Types and creators (`mac_metadata`), resources (`mac_list_resources`, `mac_read_resource`) and icons
// (`mac_get_icon`) of classic Mac files.

#if !os(WASI)
public import Foundation
public import MCP
import AFPProtocol
import AFPSession
import AfterTalkClient
import ClassicMacArchives
import Shared
import Utilities

extension StandaloneMCPBackend {

    // MARK: - Classic Mac Metadata, Resources, Media & Icons

    public func macMetadata(
        action: String,
        target: FileTarget,
        fileType: String?,
        creator: String?
    ) async throws -> Value {
        switch action.lowercased() {
        case "detect_type":
            let file = try await extractClassicMacFile(target: target)
            let detected = FileTypeDetector.detect(data: file.dataFork, filename: file.filename)
            return .object([
                "name": .string(file.filename),
                "current_file_type": .string(file.fileType.stringValue),
                "current_creator": .string(file.creator.stringValue),
                "detected_file_type": detected.map { .string($0.type) } ?? .null,
                "detected_creator": detected.map { .string($0.creator) } ?? .null,
                "detected_description": detected.map { .string($0.description) } ?? .null,
            ])

        case "set_type_creator":
            guard let ft = fileType, let cr = creator else {
                throw AfterTalkMCPError.invalidArgument("'file_type' and 'creator' are required for set_type_creator.")
            }
            switch target {
            case .afp(let sid, let volume, let path):
                let normPath = try await withAFPVolume(sid, volume: volume) { session, volName in
                    let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
                    try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                        try await session.setTypeCreator(leaf, type: ft, creator: cr)
                    }
                    return normPath
                }
                return .object(["path": .string(normPath), "file_type": .string(ft), "creator": .string(cr), "ok": .bool(true)])
            case .local(let rawPath):
                let expanded = try resolveLocalPath(rawPath)
                var fi = MetadataPreserver.getFinderInfo(at: expanded) ?? FinderInfo()
                fi.fileType = FourCharCode(ft)
                fi.creator = FourCharCode(cr)
                guard MetadataPreserver.setFinderInfo(fi, at: expanded) else {
                    throw AfterTalkMCPError.operationFailed("Could not save the file type of '\(expanded)'.")
                }
                return .object(["path": .string(expanded), "file_type": .string(ft), "creator": .string(cr), "ok": .bool(true)])
            default:
                throw AfterTalkMCPError.invalidArgument("set_type_creator is only supported on 'afp' and 'local' targets.")
            }

        case "query_dtdb":
            guard case .afp(let sid, let volume, _) = target else {
                throw AfterTalkMCPError.invalidArgument("query_dtdb requires an 'afp' FileTarget with session_id.")
            }
            guard let cr = creator, !cr.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'creator' is required for query_dtdb.")
            }
            let entries = try await withAFPVolume(sid, volume: volume) { session, _ in
                guard let volID = await session.currentVolumeID else {
                    throw AfterTalkMCPError.invalidArgument("No volume is open on session '\(sid)'.")
                }
                return try await DesktopDBInspector.queryIcons(
                    client: await session.afpClient,
                    volumeID: volID,
                    creator: cr,
                    fileType: fileType
                )
            }
            return .object([
                "creator": .string(cr),
                "count": .int(entries.count),
                "entries": MCPValueCodec.encodeValue(entries),
            ])

        default:
            throw AfterTalkMCPError.invalidArgument("Unknown mac_metadata action '\(action)'.")
        }
    }

    public func listResources(target: FileTarget, resourceType: String?) async throws -> Value {
        let listing: ResourceForkListing
        switch target {
        case .afp(let sid, let volume, let path):
            listing = try await withAFPVolume(sid, volume: volume) { session, volName in
                let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
                return try await self.withRemoteParent(session: session, slashPath: normPath) { leaf in
                    try await ResourceForkInspector.listRemote(session: session, path: leaf, filterType: resourceType)
                }
            }
        default:
            let file = try await extractClassicMacFile(target: target)
            listing = try ResourceForkInspector.list(from: file.resourceFork, filterType: resourceType)
        }
        return MCPValueCodec.encodeValue(listing)
    }

    public func readResource(
        target: FileTarget,
        resourceType: String,
        resourceID: Int16,
        format: String
    ) async throws -> (payload: Value, mediaContent: [Tool.Content]) {
        let rawBytes: Data
        let dataForkForStyl: Data?
        let siblingResources: [ResourceFork.Resource]

        switch target {
        case .afp(let sid, let volume, let path):
            (rawBytes, dataForkForStyl) = try await withAFPVolume(sid, volume: volume) { session, volName in
                let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
                return try await self.withRemoteParent(session: session, slashPath: normPath) { leaf -> (Data, Data?) in
                    let bytes = try await ResourceForkInspector.readRemote(session: session, path: leaf, type: resourceType, id: resourceID).data
                    let text = resourceType == "styl" ? try? await session.download(leaf).dataFork : nil
                    return (bytes, text)
                }
            }
            siblingResources = []
        default:
            let file = try await extractClassicMacFile(target: target)
            rawBytes = try ResourceForkInspector.read(from: file.resourceFork, type: resourceType, id: resourceID).data
            dataForkForStyl = resourceType == "styl" ? file.dataFork : nil
            siblingResources = ResourceFork.parse(file.resourceFork) ?? []
        }

        let lowerFmt = format.lowercased()
        var payload: [String: Value] = [
            "type": .string(resourceType),
            "id": .int(Int(resourceID)),
            "length": .int(rawBytes.count),
        ]
        var media: [Tool.Content] = []

        if lowerFmt == "disasm" {
            let disasm = Mac68KDisassembler.disassemble(rawBytes, resourceType: resourceType, resourceID: resourceID)
            payload["decoded_kind"] = .string("code68k")
            payload["code_start_offset"] = .int(disasm.codeStartOffset)
            payload["instruction_count"] = .int(disasm.instructions.count)
            payload["header_lines"] = .array(disasm.headerLines.map { .string($0) })
            payload["referenced_traps"] = .array(disasm.referencedTraps.map { .string($0) })
            payload["assembly"] = .string(disasm.formattedAssembly())
            return (.object(payload), media)
        }

        if lowerFmt == "auto" || lowerFmt == "media" {
            if let decoded = MacResourceDecoder.decode(
                type: resourceType,
                id: resourceID,
                data: rawBytes,
                allResources: siblingResources,
                pairedDataFork: dataForkForStyl
            ) {
                switch decoded {
                case .pict(let pict):
                    payload["decoded_kind"] = .string("PICT")
                    payload["width"] = .int(pict.width)
                    payload["height"] = .int(pict.height)
                    payload["version"] = .int(pict.version)
                    payload["extracted_text"] = .array(pict.extractedText.map { .string($0) })
                    if let png = MacResourceDecoder.exportPNG(for: decoded) {
                        media.append(.image(png, mimeType: "image/png"))
                    }
                    return (.object(payload), media)

                case .sound(let snd):
                    let wav = snd.wavData()
                    let durationSec = Double(snd.frameCount) / max(1.0, snd.sampleRate)
                    payload["decoded_kind"] = .string("snd")
                    payload["sample_rate_hz"] = .double(snd.sampleRate)
                    payload["channels"] = .int(snd.channels)
                    payload["duration_seconds"] = .double(durationSec)
                    payload["wav_bytes"] = .int(wav.count)
                    media.append(.audio(wav, mimeType: "audio/wav"))
                    return (.object(payload), media)

                case .styledText(let records, let doc):
                    payload["decoded_kind"] = .string("styl")
                    if let styled = doc {
                        payload["plain_text"] = .string(styled.plainText)
                        payload["runs"] = .array(styled.runs.map { run in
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
                        payload["style_records"] = .int(records.count)
                        payload["formatted_text"] = .string(MacResourceDecoder.formatText(for: decoded))
                    }
                    return (.object(payload), media)

                case .size(let size):
                    payload["decoded_kind"] = .string("SIZE")
                    payload["flags_raw"] = .int(Int(size.flagsRaw))
                    payload["preferred_bytes"] = .int(Int(size.preferredBytes))
                    payload["minimum_bytes"] = .int(Int(size.minimumBytes))
                    payload["accept_suspend_resume_events"] = .bool(size.acceptSuspendResumeEvents)
                    payload["can_background"] = .bool(size.canBackground)
                    payload["does_activate_on_fg_switch"] = .bool(size.doesActivateOnFGSwitch)
                    payload["only_background"] = .bool(size.onlyBackground)
                    payload["get_front_clicks"] = .bool(size.getFrontClicks)
                    payload["accept_died_events"] = .bool(size.acceptAppDiedEvents)
                    payload["is_32bit_compatible"] = .bool(size.is32BitCompatible)
                    payload["is_high_level_event_aware"] = .bool(size.isHighLevelEventAware)
                    payload["local_and_remote_hl_events"] = .bool(size.localAndRemoteHLEvents)
                    payload["is_stationery_aware"] = .bool(size.isStationeryAware)
                    payload["use_text_edit_services"] = .bool(size.useTextEditServices)
                    payload["is_display_manager_aware"] = .bool(size.isDisplayManagerAware)
                    return (.object(payload), media)

                case .vers(let vers):
                    payload["decoded_kind"] = .string("vers")
                    payload["major_bcd"] = .int(Int(vers.majorBCD))
                    payload["minor_bcd"] = .int(Int(vers.minorBugfixBCD))
                    payload["numeric_version"] = .string(vers.formattedNumericVersion)
                    payload["stage"] = .string(vers.stageName)
                    payload["region_code"] = .int(Int(vers.regionCode))
                    payload["region_name"] = .string(vers.regionName)
                    payload["short_version"] = .string(vers.shortVersion)
                    payload["long_version"] = .string(vers.longVersion)
                    return (.object(payload), media)

                case .str(let str):
                    payload["decoded_kind"] = .string("STR")
                    payload["text"] = .string(str.text)
                    return (.object(payload), media)

                case .strList(let list):
                    payload["decoded_kind"] = .string("STR#")
                    payload["strings"] = .array(list.strings.map { .string($0) })
                    return (.object(payload), media)

                case .plainText(let txt):
                    payload["decoded_kind"] = .string("TEXT")
                    payload["text"] = .string(txt)
                    return (.object(payload), media)

                case .dlog(let dlog, let ditl):
                    payload["decoded_kind"] = .string("DLOG")
                    payload["dlog"] = MCPValueCodec.encodeValue(dlog)
                    if let ditl { payload["ditl"] = MCPValueCodec.encodeValue(ditl) }
                    payload["formatted_text"] = .string(MacResourceDecoder.formatText(for: decoded))
                    return (.object(payload), media)

                case .ditl(let ditl):
                    payload["decoded_kind"] = .string("DITL")
                    payload["ditl"] = MCPValueCodec.encodeValue(ditl)
                    payload["formatted_text"] = .string(MacResourceDecoder.formatText(for: decoded))
                    return (.object(payload), media)

                case .alrt(let alrt, let ditl):
                    payload["decoded_kind"] = .string("ALRT")
                    payload["alrt"] = MCPValueCodec.encodeValue(alrt)
                    if let ditl { payload["ditl"] = MCPValueCodec.encodeValue(ditl) }
                    payload["formatted_text"] = .string(MacResourceDecoder.formatText(for: decoded))
                    return (.object(payload), media)

                case .wind(let wind):
                    payload["decoded_kind"] = .string("WIND")
                    payload["wind"] = MCPValueCodec.encodeValue(wind)
                    payload["formatted_text"] = .string(MacResourceDecoder.formatText(for: decoded))
                    return (.object(payload), media)

                case .menu(let menu):
                    payload["decoded_kind"] = .string("MENU")
                    payload["menu"] = MCPValueCodec.encodeValue(menu)
                    payload["formatted_text"] = .string(MacResourceDecoder.formatText(for: decoded))
                    return (.object(payload), media)

                case .mbar(let mbar, let menus):
                    payload["decoded_kind"] = .string("MBAR")
                    payload["mbar"] = MCPValueCodec.encodeValue(mbar)
                    payload["menus"] = MCPValueCodec.encodeValue(mbar.menuIDs.compactMap { menus[$0] })
                    payload["formatted_text"] = .string(MacResourceDecoder.formatText(for: decoded))
                    return (.object(payload), media)

                case .bndl(let bndl):
                    payload["decoded_kind"] = .string("BNDL")
                    payload["bndl"] = MCPValueCodec.encodeValue(bndl)
                    return (.object(payload), media)

                case .fref(let fref):
                    payload["decoded_kind"] = .string("FREF")
                    payload["fref"] = MCPValueCodec.encodeValue(fref)
                    return (.object(payload), media)

                case .cfrg(let cfrg):
                    payload["decoded_kind"] = .string("cfrg")
                    payload["cfrg"] = MCPValueCodec.encodeValue(cfrg)
                    return (.object(payload), media)

                case .clut(let clut):
                    payload["decoded_kind"] = .string("clut")
                    payload["clut"] = MCPValueCodec.encodeValue(clut)
                    return (.object(payload), media)

                case .pltt(let pltt):
                    payload["decoded_kind"] = .string("pltt")
                    payload["pltt"] = MCPValueCodec.encodeValue(pltt)
                    return (.object(payload), media)

                case .curs(let curs):
                    payload["decoded_kind"] = .string("CURS")
                    payload["width"] = .int(curs.width)
                    payload["height"] = .int(curs.height)
                    payload["hotspot"] = MCPValueCodec.encodeValue(curs.hotspot)
                    if let png = curs.toPNG() { media.append(.image(png, mimeType: "image/png")) }
                    return (.object(payload), media)

                case .crsr(let crsr):
                    payload["decoded_kind"] = .string("crsr")
                    payload["width"] = .int(crsr.width)
                    payload["height"] = .int(crsr.height)
                    payload["pixel_size"] = .int(crsr.pixelSize)
                    payload["hotspot"] = MCPValueCodec.encodeValue(crsr.hotspot)
                    if let png = crsr.toPNG() { media.append(.image(png, mimeType: "image/png")) }
                    return (.object(payload), media)

                case .pat(let pat):
                    payload["decoded_kind"] = .string("PAT ")
                    payload["width"] = .int(8)
                    payload["height"] = .int(8)
                    payload["rows_hex"] = .string(pat.rows.map { $0.hex(2) }.joined(separator: " "))
                    if let png = pat.toPNG() { media.append(.image(png, mimeType: "image/png")) }
                    return (.object(payload), media)

                case .ppat(let ppat):
                    payload["decoded_kind"] = .string("ppat")
                    payload["width"] = .int(ppat.width)
                    payload["height"] = .int(ppat.height)
                    payload["pixel_size"] = .int(ppat.pixelSize)
                    if let png = ppat.toPNG() { media.append(.image(png, mimeType: "image/png")) }
                    return (.object(payload), media)

                case .cicn(let cicn):
                    payload["decoded_kind"] = .string("cicn")
                    payload["width"] = .int(cicn.width)
                    payload["height"] = .int(cicn.height)
                    payload["pixel_size"] = .int(cicn.pixelSize)
                    if let png = cicn.toPNG() { media.append(.image(png, mimeType: "image/png")) }
                    return (.object(payload), media)

                case .icon(let icon, let mask):
                    payload["decoded_kind"] = .string(resourceType)
                    payload["width"] = .int(icon.width)
                    payload["height"] = .int(icon.height)
                    payload["has_mask"] = .bool(mask != nil)
                    if let png = MacResourceDecoder.exportPNG(for: decoded) {
                        media.append(.image(png, mimeType: "image/png"))
                    }
                    return (.object(payload), media)

                case .font(let font):
                    payload["decoded_kind"] = .string(resourceType)
                    payload["first_char"] = .int(font.firstChar)
                    payload["last_char"] = .int(font.lastChar)
                    payload["defined_glyphs"] = .int(font.definedGlyphCount)
                    payload["ascent"] = .int(font.ascent)
                    payload["descent"] = .int(font.descent)
                    payload["leading"] = .int(font.leading)
                    payload["wid_max"] = .int(font.widMax)
                    payload["f_rect_height"] = .int(font.fRectHeight)
                    if let png = font.toPNG() { media.append(.image(png, mimeType: "image/png")) }
                    return (.object(payload), media)

                case .code68k(let disasm):
                    payload["decoded_kind"] = .string("code68k")
                    payload["code_start_offset"] = .int(disasm.codeStartOffset)
                    payload["instruction_count"] = .int(disasm.instructions.count)
                    payload["header_lines"] = .array(disasm.headerLines.map { .string($0) })
                    payload["referenced_traps"] = .array(disasm.referencedTraps.map { .string($0) })
                    payload["assembly"] = .string(disasm.formattedAssembly())
                    return (.object(payload), media)
                }
            }
        }

        if lowerFmt == "text" {
            payload["text"] = .string((MacRomanCodec.decode(rawBytes) ?? "").replacingOccurrences(of: "\r", with: "\n"))
        } else if lowerFmt == "hex" {
            payload["hex"] = .string(rawBytes.map { $0.hex(2, uppercase: false) }.joined(separator: " "))
        } else {
            payload["base64"] = .string(rawBytes.base64EncodedString())
        }
        return (.object(payload), media)
    }

    public func getIcon(
        target: FileTarget?,
        sessionID: String?,
        volume: String? = nil,
        creator: String?,
        fileType: String?,
        size: Int
    ) async throws -> (payload: Value, pngData: Data) {
        let preferSmall = (size == 16)

        if let sid = sessionID, let cr = creator, let ft = fileType {
            let fetched = try await withAFPVolume(sid, volume: volume) { session, _ in
                guard let volID = await session.currentVolumeID else {
                    throw AfterTalkMCPError.invalidArgument("No volume is open on session '\(sid)'.")
                }
                let client = await session.afpClient
                let dtRef = try await client.openDT(volumeID: volID)
                let icon = await AFPIconFetcher.fetchFromDesktopDB(
                    client: client,
                    dtRefNum: dtRef,
                    creator: FourCharCode(cr),
                    fileType: FourCharCode(ft)
                )
                try? await client.closeDT(dtRefNum: dtRef)
                return icon
            }
            if let iconData = fetched,
               let icon = MacIconParser.parseIcon(data: iconData.data, type: iconData.type, maskData: iconData.maskData),
               let png = icon.toPNG() {
                return (
                    .object(["source": .string("dtdb"), "creator": .string(cr), "file_type": .string(ft), "width": .int(icon.width), "height": .int(icon.height)]),
                    png
                )
            }
            throw AfterTalkMCPError.operationFailed("No Desktop DB icon found for \(cr)/\(ft).")
        }

        guard let target else {
            throw AfterTalkMCPError.invalidArgument("Provide 'target' or ('session_id', 'creator', 'file_type').")
        }
        let file = try await extractClassicMacFile(target: target)
        let effectiveFileType = fileType ?? (file.fileType.value != 0 ? file.fileType.stringValue : nil)
        guard let extracted = MacIconParser.extractIconWithMetadata(
            from: file.resourceFork,
            preferSmall: preferSmall,
            fileType: effectiveFileType
        ),
              let png = extracted.icon.toPNG() else {
            throw AfterTalkMCPError.operationFailed("No Classic Mac icon resource (icl8/icl4/ICN#/ics8/ics4/ics#) found.")
        }
        return (
            .object([
                "source": .string("resource_fork"),
                "name": .string(file.filename),
                "resource_type": .string(extracted.resourceType),
                "resource_id": .int(Int(extracted.resourceID)),
                "width": .int(extracted.icon.width),
                "height": .int(extracted.icon.height),
            ]),
            png
        )
    }
}
#endif

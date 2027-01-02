// StandaloneMCPBackend+ClassicMac.swift
// AfterTalkMCP
//
// Classic Mac metadata (`mac_metadata`), streaming resource fork listing & decoding
// (`mac_list_resources`, `mac_read_resource`: PICT -> PNG, snd -> WAV, styl, vers,
// SIZE, STR, STR#, TEXT), Classic Mac icons (`mac_get_icon`), and MacBinary / BinHex
// encoding (`mac_encode_archive`).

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

    public func encodeArchive(
        source: FileTarget,
        outputLocalPath: String,
        format: String,
        macBinaryVersion: Int?,
        overwrite: Bool
    ) async throws -> Value {
        if !overwrite { try Self.requireAbsent(try resolveLocalPath(outputLocalPath)) }
        let classicFile = try await extractClassicMacFile(target: source)
        let encoded: Data
        let lowerFormat = format.lowercased()
        switch lowerFormat {
        case "macbinary", "bin":
            let ver: MacBinaryVersion
            switch macBinaryVersion ?? 3 {
            case 1: ver = .v1
            case 2: ver = .v2
            default: ver = .v3
            }
            encoded = MacBinary.encode(classicFile, version: ver)
        case "binhex", "hqx":
            encoded = BinHex4.encode(classicFile)
        case "maczip", "zip":
            encoded = try MacZipArchive.encode(classicFile, compress: true)
        default:
            throw AfterTalkMCPError.invalidArgument("Unsupported archive format '\(format)'. Use 'macbinary', 'binhex', or 'maczip'.")
        }
        let expanded = try resolveLocalPath(outputLocalPath)
        let dstURL = URL(fileURLWithPath: expanded)
        try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded.write(to: dstURL, options: overwrite ? .atomic : .withoutOverwriting)
        #if os(Linux)
        // It belongs to the file that was there.
        if overwrite { try MetadataPreserver.removeSidecar(at: expanded) }
        #endif
        if source.isOnServer { dstURL.markAsDownloaded() }
        return .object([
            "output_path": .string(expanded),
            "format": .string(lowerFormat),
            "bytes_written": .int(encoded.count),
            "source_name": .string(classicFile.filename),
        ])
    }

    /// Build `ClassicMacUnpackOptions` from the limits that an MCP client asked for.
    ///
    /// A dry run is open to read-only clients, so it can lower the default limits against archive bombs
    /// but not raise them. Only a client that may change files can write, and it may raise them.
    static func clampedUnpackOptions(
        maxDepth: Int,
        maxTotalBytes: Int64,
        maxFileCount: Int,
        unpackDiskImages: Bool = true,
        unpackZip: Bool = true,
        strictDepth: Bool = false,
        isDryRun: Bool
    ) -> ClassicMacUnpackOptions {
        let defaults = ClassicMacUnpackOptions.defaultOptions
        let totalBytes = max(1, isDryRun ? min(defaults.maxTotalBytes, maxTotalBytes) : maxTotalBytes)
        return ClassicMacUnpackOptions(
            maxDepth: max(1, min(16, maxDepth)),
            maxTotalBytes: totalBytes,
            maxSingleFileBytes: min(totalBytes, defaults.maxSingleFileBytes),
            maxFileCount: max(1, isDryRun ? min(defaults.maxFileCount, maxFileCount) : maxFileCount),
            unpackDiskImages: unpackDiskImages,
            unpackMacZip: unpackZip,
            depthLimitPolicy: strictDepth ? .fail : .keepAsLeaf
        )
    }

    public func unpackArchive(
        source: FileTarget,
        destination: FileTarget? = nil,
        maxDepth: Int = 4,
        maxTotalBytes: Int64 = 256 * 1024 * 1024,
        maxFileCount: Int = 4096,
        unpackDiskImages: Bool = true,
        unpackZip: Bool = true,
        strictDepth: Bool = false,
        dryRun: Bool = false,
        wrapMultipleRoots: Bool = true,
        createParents: Bool = true
    ) async throws -> Value {
        let classicSource = try await extractClassicMacFile(target: source)
        let effectiveDryRun = dryRun || (destination == nil)
        let options = Self.clampedUnpackOptions(
            maxDepth: maxDepth,
            maxTotalBytes: maxTotalBytes,
            maxFileCount: maxFileCount,
            unpackDiskImages: unpackDiskImages,
            unpackZip: unpackZip,
            strictDepth: strictDepth,
            isDryRun: effectiveDryRun
        )

        let rsrcOpt: Data? = classicSource.resourceFork.isEmpty ? nil : classicSource.resourceFork
        let unpacked = try ClassicMacUnpacker.unpack(
            dataFork: classicSource.dataFork,
            resourceFork: rsrcOpt,
            filename: classicSource.filename,
            options: options
        )

        let layersValue: [Value] = unpacked.layers.map { layer in
            .object([
                "depth": .int(layer.depth),
                "format": .string(layer.format.rawValue),
                "label": .string(layer.label),
                "source_name": .string(layer.sourceName),
            ])
        }
        let entriesValue: [Value] = unpacked.flattenedEntries.map { entry in
            var obj: [String: Value] = [
                "path": .string(entry.relativePath),
                "is_directory": .bool(entry.isDirectory),
            ]
            if let file = entry.file {
                obj["file_type"] = .string(file.fileType.stringValue)
                obj["creator"] = .string(file.creator.stringValue)
                obj["data_fork_bytes"] = .int(file.dataFork.count)
                obj["resource_fork_bytes"] = .int(file.resourceFork.count)
                obj["finder_flags"] = .int(Int(file.finderFlags.rawValue))
                obj["protected"] = .bool(file.isProtected)
            } else if let fi = entry.directoryFinderInfo {
                obj["finder_flags"] = .int(Int(fi.finderFlags.rawValue))
            }
            if let created = entry.creationDate {
                obj["creation_date"] = .string(ISO8601DateFormatter().string(from: created))
            }
            if let modified = entry.modificationDate {
                obj["modification_date"] = .string(ISO8601DateFormatter().string(from: modified))
            }
            return .object(obj)
        }

        var response: [String: Value] = [
            "dry_run": .bool(effectiveDryRun),
            "source_name": .string(unpacked.sourceName),
            "layer_chain": .string(unpacked.layerChainSummary),
            "layers": .array(layersValue),
            "file_count": .int(unpacked.fileCount),
            "directory_count": .int(unpacked.directoryCount),
            "total_data_fork_bytes": .int(Int(clamping: unpacked.totalDataForkBytes)),
            "total_resource_fork_bytes": .int(Int(clamping: unpacked.totalResourceForkBytes)),
            "max_depth_reached": .int(unpacked.maxDepthReached),
            "hit_depth_limit": .bool(unpacked.hitDepthLimit),
            "warnings": .array(unpacked.warnings.map { .string($0) }),
            "entries": .array(entriesValue),
        ]

        if effectiveDryRun {
            return .object(response)
        }

        guard let destination else {
            return .object(response)
        }

        switch destination {
        case .local(let rawPath):
            let expanded = try resolveLocalPath(rawPath)
            let destURL = URL(fileURLWithPath: expanded, isDirectory: true)
            let summary = try ClassicMacLocalUnpackWriter.write(
                unpacked,
                to: destURL,
                wrapMultipleRoots: wrapMultipleRoots,
                isDownloaded: source.isOnServer
            )
            response["destination_kind"] = .string("local")
            response["destination_path"] = .string(expanded)
            response["created_roots"] = .array(summary.rootNames.map { .string($0) })
            response["files_written"] = .int(summary.filesWritten)
            response["directories_created"] = .int(summary.directoriesCreated)
            return .object(response)

        case .afp(let sid, let volume, let rawPath):
            let (normPath, summary) = try await withAFPVolume(sid, volume: volume) { session, volName -> (String, ClassicMacUnpackWriteSummary) in
                let normPath = MCPPathNormalizer.slashPath(rawPath, volumeName: volName)
                let comps = Self.components(of: normPath)
                try await session.changeDirectory("/")
                for comp in comps {
                    do {
                        try await session.changeDirectory(named: comp)
                    } catch {
                        if createParents {
                            try await session.createDirectory(comp)
                            try await session.changeDirectory(named: comp)
                        } else {
                            try? await session.changeDirectory("/")
                            throw error
                        }
                    }
                }
                guard let volumeID = await session.currentVolumeID else {
                    try? await session.changeDirectory("/")
                    throw AfterTalkMCPError.invalidArgument("No AFP volume is open on session '\(sid)'.")
                }
                let dirID = await session.directoryID
                let client = await session.afpClient
                let written = try await ClassicMacAFPUnpackUploader.upload(
                    unpacked,
                    client: client,
                    volumeID: volumeID,
                    directoryID: dirID,
                    wrapMultipleRoots: wrapMultipleRoots
                )
                try? await session.changeDirectory("/")
                return (normPath, written)
            }

            response["destination_kind"] = .string("afp")
            response["session_id"] = .string(sid)
            response["destination_path"] = .string(normPath)
            response["created_roots"] = .array(summary.rootNames.map { .string($0) })
            response["files_written"] = .int(summary.filesWritten)
            response["directories_created"] = .int(summary.directoriesCreated)
            return .object(response)

        case .diskImage, .archive:
            throw AfterTalkMCPError.invalidArgument("Destination for mac_unpack_archive must be an 'afp' or 'local' FileTarget.")
        }
    }

    public func decodeMedia(
        target: FileTarget,
        format: String,
        cardIndex: Int,
        includeScripts: Bool,
        includeImage: Bool,
        includePartOverlays: Bool
    ) async throws -> (payload: Value, mediaContent: [Tool.Content]) {
        let file = try await extractClassicMacFile(target: target)
        let data = file.dataFork
        let lowerFmt = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let typeStr = file.fileType.value != 0 ? file.fileType.stringValue : ""
        let ext = QuickLookClassifier.lowercaseExtension(of: file.filename)

        let resolvedFormat: String
        if lowerFmt == "auto" || lowerFmt.isEmpty {
            if typeStr == "STAK" || ext == "stak" || ext == "hc" || ext == "stack" || HyperCardStackDecoder.looksLikeHyperCardStack(data) {
                resolvedFormat = "hypercard"
            } else if typeStr == "PNTG" || ext == "pntg" || ext == "mpnt" || ext == "mac" || MacPaintDecoder.looksLikeMacPaint(data) {
                resolvedFormat = "macpaint"
            } else if typeStr == "PICT" || ext == "pict" || ext == "pct" || MacPICTDecoder.looksLikePICT(data) {
                resolvedFormat = "pict"
            } else {
                throw AfterTalkMCPError.operationFailed("Could not auto-detect MacPaint ('PNTG'), HyperCard ('STAK'), or QuickDraw ('PICT') format in '\(file.filename)'.")
            }
        } else {
            resolvedFormat = lowerFmt
        }

        var media: [Tool.Content] = []

        switch resolvedFormat {
        case "macpaint", "pntg":
            guard let mp = MacPaintDecoder.decode(data) else {
                throw AfterTalkMCPError.operationFailed("Failed to decode '\(file.filename)' as a MacPaint ('PNTG') document.")
            }
            if includeImage, let png = mp.toPNG() {
                media.append(.image(png, mimeType: "image/png"))
            }
            let payload: Value = .object([
                "format": .string("macpaint"),
                "name": .string(file.filename),
                "width": .int(mp.width),
                "height": .int(mp.height),
                "version": .int(Int(mp.version)),
                "had_macbinary_header": .bool(mp.hadMacBinaryHeader),
                "has_custom_patterns": .bool(mp.hasCustomPatterns),
                "pattern_count": .int(mp.patterns.count),
                "decoded_scanlines": .int(mp.decodedScanlines),
            ])
            return (payload, media)

        case "hypercard", "stak":
            guard let stack = HyperCardStackDecoder.decode(data) else {
                throw AfterTalkMCPError.operationFailed("Failed to decode '\(file.filename)' as a HyperCard ('STAK') stack.")
            }
            let zeroBasedCard = max(0, cardIndex - 1)
            if !stack.cards.isEmpty && zeroBasedCard >= stack.cards.count {
                throw AfterTalkMCPError.invalidArgument("'card_index' \(cardIndex) is out of range (stack has \(stack.cards.count) card(s)).")
            }
            if includeImage && !stack.cards.isEmpty,
               let png = stack.renderCardPNG(cardIndex: zeroBasedCard, includePartOverlays: includePartOverlays) {
                media.append(.image(png, mimeType: "image/png"))
            }

            let cardsValue: [Value] = stack.cards.enumerated().map { idx, card in
                let bg = stack.background(for: card)
                let allParts = (bg?.parts ?? []) + card.parts
                let fields: [Value] = allParts.filter { $0.kind == .field }.map { part in
                    .object([
                        "id": .int(Int(part.id)),
                        "scope": .string(part.isBackgroundPart ? "background" : "card"),
                        "name": .string(part.name),
                        "style": .string(part.style.label),
                        "visible": .bool(part.isVisible),
                        "rect": .array([.int(part.rect.left), .int(part.rect.top), .int(part.rect.right), .int(part.rect.bottom)]),
                        "text": .string(stack.resolvedText(for: part, on: card, background: bg)),
                    ])
                }
                let buttons: [Value] = allParts.filter { $0.kind == .button }.map { part in
                    .object([
                        "id": .int(Int(part.id)),
                        "scope": .string(part.isBackgroundPart ? "background" : "card"),
                        "name": .string(part.name),
                        "style": .string(part.style.label),
                        "visible": .bool(part.isVisible),
                        "hilite": .bool(part.hilite),
                        "rect": .array([.int(part.rect.left), .int(part.rect.top), .int(part.rect.right), .int(part.rect.bottom)]),
                    ])
                }
                return .object([
                    "card_number": .int(idx + 1),
                    "id": .int(Int(card.id)),
                    "name": .string(card.name),
                    "background_id": .int(Int(card.backgroundID)),
                    "bitmap_id": .int(Int(card.bitmapID)),
                    "marked": .bool(card.isMarked),
                    "fields": .array(fields),
                    "buttons": .array(buttons),
                ])
            }

            let allScripts = stack.allScripts()
            var obj: [String: Value] = [
                "format": .string("hypercard"),
                "name": .string(file.filename),
                "hypercard_version": .string(stack.isHyperCard2 ? "2.x" : "1.x"),
                "format_version": .int(Int(stack.formatVersion)),
                "created_by_version": .string(stack.createdByVersion),
                "modified_by_version": .string(stack.modifiedByVersion),
                "card_width": .int(stack.cardWidth),
                "card_height": .int(stack.cardHeight),
                "card_count": .int(stack.cards.count),
                "background_count": .int(stack.backgrounds.count),
                "bitmap_count": .int(stack.bitmaps.count),
                "script_count": .int(allScripts.count),
                "rendered_card_index": .int(stack.cards.isEmpty ? 0 : (zeroBasedCard + 1)),
                "user_level": .int(Int(stack.userLevel)),
                "password_protected": .bool(stack.isPasswordProtected),
                "cards": .array(cardsValue),
                "block_counts": .object(stack.blockCounts.mapValues { .int($0) }),
            ]
            if includeScripts {
                obj["scripts"] = .array(allScripts.map { entry in
                    .object([
                        "owner_kind": .string(entry.ownerKind),
                        "owner_id": .int(Int(entry.ownerID)),
                        "owner_name": .string(entry.ownerName),
                        "display_title": .string(entry.displayTitle),
                        "card_number": entry.cardIndex.map { .int($0 + 1) } ?? .null,
                        "script": .string(entry.script),
                    ])
                })
            }
            return (.object(obj), media)

        case "pict":
            guard let pict = MacPICTDecoder.decode(data, hasFileHeader: nil) else {
                throw AfterTalkMCPError.operationFailed("Failed to decode '\(file.filename)' as a QuickDraw PICT image.")
            }
            if includeImage {
                // A JPEG inside the picture is handed on as it is, after the drawings beside it if there are any.
                // Of other QuickTime formats there is no image.
                if let converted = MacClipboardCodec.classicPICTToHostPNG(data) {
                    media.append(.image(converted.png, mimeType: "image/png"))
                    for file in pict.embeddedImages.prefix(8) where file.starts(with: [0xFF, 0xD8]) {
                        media.append(.image(file, mimeType: "image/jpeg"))
                    }
                } else if let converted = MacClipboardCodec.classicPICTToHostJPEG(data) {
                    media.append(.image(converted.jpeg, mimeType: "image/jpeg"))
                }
            }
            let payload: Value = .object([
                "format": .string("pict"),
                "embedded_format": pict.embeddedImageFormat.map { .string($0) } ?? .null,
                "name": .string(file.filename),
                "version": .int(pict.version),
                "width": .int(pict.width),
                "height": .int(pict.height),
                "extracted_text": .array(pict.extractedText.map { .string($0) }),
            ])
            return (payload, media)

        default:
            throw AfterTalkMCPError.invalidArgument("Unsupported format '\(format)'. Use 'auto', 'macpaint', 'hypercard', or 'pict'.")
        }
    }
}
#endif

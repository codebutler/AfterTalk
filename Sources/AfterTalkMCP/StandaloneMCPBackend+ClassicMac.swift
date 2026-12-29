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
                let managed = try await requireSession(sid, ensuringVolume: volume)
                let volName = await managed.session.volumeName ?? volume ?? ""
                let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
                try await coordinator.withExclusiveAccess(for: sid) {
                    try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                        try await managed.session.setTypeCreator(leaf, type: ft, creator: cr)
                    }
                }
                return .object(["path": .string(normPath), "file_type": .string(ft), "creator": .string(cr), "ok": .bool(true)])
            case .local(let rawPath):
                let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
                var fi = MetadataPreserver.getFinderInfo(at: expanded) ?? FinderInfo()
                fi.fileType = FourCharCode(ft)
                fi.creator = FourCharCode(cr)
                MetadataPreserver.setFinderInfo(fi, at: expanded)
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
            let managed = try await requireSession(sid, ensuringVolume: volume)
            guard let volID = await managed.session.currentVolumeID else {
                throw AfterTalkMCPError.invalidArgument("No volume is open on session '\(sid)'.")
            }
            let client = await managed.session.afpClient
            let entries = try await DesktopDBInspector.queryIcons(
                client: client,
                volumeID: volID,
                creator: cr,
                fileType: fileType
            )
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
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            listing = try await coordinator.withExclusiveAccess(for: sid) {
                try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    try await ResourceForkInspector.listRemote(session: managed.session, path: leaf, filterType: resourceType)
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

        switch target {
        case .afp(let sid, let volume, let path):
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            rawBytes = try await coordinator.withExclusiveAccess(for: sid) {
                try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    try await ResourceForkInspector.readRemote(session: managed.session, path: leaf, type: resourceType, id: resourceID).data
                }
            }
            if resourceType == "styl" {
                dataForkForStyl = try? await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    try await managed.session.download(leaf).dataFork
                }
            } else {
                dataForkForStyl = nil
            }
        default:
            let file = try await extractClassicMacFile(target: target)
            rawBytes = try ResourceForkInspector.read(from: file.resourceFork, type: resourceType, id: resourceID).data
            dataForkForStyl = resourceType == "styl" ? file.dataFork : nil
        }

        let lowerFmt = format.lowercased()
        var payload: [String: Value] = [
            "type": .string(resourceType),
            "id": .int(Int(resourceID)),
            "length": .int(rawBytes.count),
        ]
        var media: [Tool.Content] = []

        if lowerFmt == "auto" || lowerFmt == "media" {
            if resourceType == "PICT", let pict = MacPICTDecoder.decode(rawBytes, hasFileHeader: false) {
                payload["decoded_kind"] = .string("PICT")
                payload["width"] = .int(pict.width)
                payload["height"] = .int(pict.height)
                payload["version"] = .int(pict.version)
                payload["extracted_text"] = .array(pict.extractedText.map { .string($0) })
                if let png = MacIconParser.MacIcon(width: pict.width, height: pict.height, rgba: Data(pict.rgba)).toPNG() {
                    media.append(.image(png, mimeType: "image/png"))
                }
                return (.object(payload), media)
            }

            if resourceType == "snd ", let snd = MacSoundDecoder.decode(rawBytes) {
                let wav = snd.wavData()
                let durationSec = Double(snd.frameCount) / max(1.0, snd.sampleRate)
                payload["decoded_kind"] = .string("snd")
                payload["sample_rate_hz"] = .double(snd.sampleRate)
                payload["channels"] = .int(snd.channels)
                payload["duration_seconds"] = .double(durationSec)
                payload["wav_bytes"] = .int(wav.count)
                media.append(.audio(wav, mimeType: "audio/wav"))
                return (.object(payload), media)
            }

            if resourceType == "styl", let textData = dataForkForStyl,
               let styled = MacStyledTextDecoder.decode(textData: textData, stylData: rawBytes) {
                payload["decoded_kind"] = .string("styl")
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
                return (.object(payload), media)
            }

            // Classic Mac OS 'SIZE' resource layout (Inside Macintosh: Macintosh Toolbox Essentials, Ch. 2, pp. 2-115..2-119):
            // 2-byte flags word + 4-byte preferred partition size + 4-byte minimum partition size (big-endian).
            if resourceType == "SIZE", rawBytes.count >= 10 {
                let flags = rawBytes.readBigEndianUInt16(at: 0)
                let preferredBytes = rawBytes.readBigEndianUInt32(at: 2)
                let minimumBytes = rawBytes.readBigEndianUInt32(at: 6)
                payload["decoded_kind"] = .string("SIZE")
                payload["flags_raw"] = .int(Int(flags))
                payload["preferred_bytes"] = .int(Int(preferredBytes))
                payload["minimum_bytes"] = .int(Int(minimumBytes))
                payload["accept_suspend_resume_events"] = .bool((flags & 0x4000) != 0)
                payload["can_background"] = .bool((flags & 0x1000) != 0)
                payload["does_activate_on_fg_switch"] = .bool((flags & 0x0800) != 0)
                payload["only_background"] = .bool((flags & 0x0400) != 0)
                payload["get_front_clicks"] = .bool((flags & 0x0200) != 0)
                payload["accept_died_events"] = .bool((flags & 0x0100) != 0)
                payload["is_32bit_compatible"] = .bool((flags & 0x0080) != 0)
                payload["is_high_level_event_aware"] = .bool((flags & 0x0040) != 0)
                payload["local_and_remote_hl_events"] = .bool((flags & 0x0020) != 0)
                payload["is_stationery_aware"] = .bool((flags & 0x0010) != 0)
                payload["use_text_edit_services"] = .bool((flags & 0x0008) != 0)
                return (.object(payload), media)
            }

            if resourceType == "vers", rawBytes.count >= 8 {
                let major = rawBytes[0]
                let minor = rawBytes[1]
                let shortLen = Int(rawBytes[6])
                let shortStr = rawBytes.count >= 7 + shortLen
                    ? (MacRomanCodec.decode(rawBytes.subdata(in: 7..<(7 + shortLen))) ?? "")
                    : ""
                let longOff = 7 + shortLen
                let longStr: String
                if rawBytes.count > longOff {
                    let longLen = Int(rawBytes[longOff])
                    longStr = rawBytes.count >= longOff + 1 + longLen
                        ? (MacRomanCodec.decode(rawBytes.subdata(in: (longOff + 1)..<(longOff + 1 + longLen))) ?? "")
                        : ""
                } else {
                    longStr = ""
                }
                payload["decoded_kind"] = .string("vers")
                payload["major_bcd"] = .int(Int(major))
                payload["minor_bcd"] = .int(Int(minor))
                payload["short_version"] = .string(shortStr)
                payload["long_version"] = .string(longStr)
                return (.object(payload), media)
            }

            if resourceType == "STR ", rawBytes.count >= 1 {
                let len = Int(rawBytes[0])
                let text = rawBytes.count >= 1 + len ? (MacRomanCodec.decode(rawBytes.subdata(in: 1..<(1 + len))) ?? "") : ""
                payload["decoded_kind"] = .string("STR")
                payload["text"] = .string(text)
                return (.object(payload), media)
            }

            if resourceType == "STR#", rawBytes.count >= 2 {
                let count = Int(rawBytes.readBigEndianUInt16(at: 0))
                var off = 2
                var strings: [String] = []
                for _ in 0..<count {
                    guard off < rawBytes.count else { break }
                    let len = Int(rawBytes[off]); off += 1
                    guard off + len <= rawBytes.count else { break }
                    strings.append(MacRomanCodec.decode(rawBytes.subdata(in: off..<(off + len))) ?? "")
                    off += len
                }
                payload["decoded_kind"] = .string("STR#")
                payload["strings"] = .array(strings.map { .string($0) })
                return (.object(payload), media)
            }

            if resourceType == "TEXT" {
                let txt = (MacRomanCodec.decode(rawBytes) ?? "").replacingOccurrences(of: "\r", with: "\n")
                payload["decoded_kind"] = .string("TEXT")
                payload["text"] = .string(txt)
                return (.object(payload), media)
            }
        }

        if lowerFmt == "text" {
            payload["text"] = .string((MacRomanCodec.decode(rawBytes) ?? "").replacingOccurrences(of: "\r", with: "\n"))
        } else if lowerFmt == "hex" {
            payload["hex"] = .string(rawBytes.map { String(format: "%02x", $0) }.joined(separator: " "))
        } else {
            payload["base64"] = .string(rawBytes.base64EncodedString())
        }
        return (.object(payload), media)
    }

    public func getIcon(
        target: FileTarget?,
        sessionID: String?,
        creator: String?,
        fileType: String?,
        size: Int
    ) async throws -> (payload: Value, pngData: Data) {
        let preferSmall = (size == 16)

        if let sid = sessionID, let cr = creator, let ft = fileType {
            let managed = try await requireSession(sid, ensuringVolume: nil)
            guard let volID = await managed.session.currentVolumeID else {
                throw AfterTalkMCPError.invalidArgument("No volume is open on session '\(sid)'.")
            }
            let client = await managed.session.afpClient
            let dtRef = try await client.openDT(volumeID: volID)
            defer { Task { try? await client.closeDT(dtRefNum: dtRef) } }
            if let iconData = await AFPIconFetcher.fetchFromDesktopDB(
                client: client,
                dtRefNum: dtRef,
                creator: FourCharCode(cr),
                fileType: FourCharCode(ft)
            ),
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
        macBinaryVersion: Int?
    ) async throws -> Value {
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
        let expanded = MCPPathNormalizer.expandLocalPath(outputLocalPath)
        let dstURL = URL(fileURLWithPath: expanded)
        try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded.write(to: dstURL, options: .atomic)
        return .object([
            "output_path": .string(expanded),
            "format": .string(lowerFormat),
            "bytes_written": .int(encoded.count),
            "source_name": .string(classicFile.filename),
        ])
    }

    public func unpackArchive(
        source: FileTarget,
        destination: FileTarget?,
        maxDepth: Int,
        maxTotalBytes: Int64,
        maxFileCount: Int,
        unpackDiskImages: Bool,
        unpackZip: Bool,
        strictDepth: Bool,
        dryRun: Bool,
        wrapMultipleRoots: Bool,
        clearHasBeenInited: Bool,
        createParents: Bool
    ) async throws -> Value {
        let classicSource = try await extractClassicMacFile(target: source)
        let options = ClassicMacUnpackOptions(
            maxDepth: max(1, min(16, maxDepth)),
            maxTotalBytes: max(1, maxTotalBytes),
            maxSingleFileBytes: min(max(1, maxTotalBytes), ClassicMacUnpackOptions.defaultOptions.maxSingleFileBytes),
            maxFileCount: max(1, maxFileCount),
            unpackDiskImages: unpackDiskImages,
            unpackMacZip: unpackZip,
            depthLimitPolicy: strictDepth ? .fail : .keepAsLeaf
        )

        let rsrcOpt: Data? = classicSource.resourceFork.isEmpty ? nil : classicSource.resourceFork
        let unpacked = try ClassicMacUnpacker.unpack(
            dataFork: classicSource.dataFork,
            resourceFork: rsrcOpt,
            filename: classicSource.filename,
            options: options
        )

        let effectiveDryRun = dryRun || (destination == nil)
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
            let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
            let destURL = URL(fileURLWithPath: expanded, isDirectory: true)
            let summary = try ClassicMacLocalUnpackWriter.write(
                unpacked,
                to: destURL,
                wrapMultipleRoots: wrapMultipleRoots
            )
            response["destination_kind"] = .string("local")
            response["destination_path"] = .string(expanded)
            response["created_roots"] = .array(summary.rootNames.map { .string($0) })
            response["files_written"] = .int(summary.filesWritten)
            response["directories_created"] = .int(summary.directoriesCreated)
            return .object(response)

        case .afp(let sid, let volume, let rawPath):
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(rawPath, volumeName: volName)
            let comps = normPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

            let summary: ClassicMacUnpackWriteSummary = try await coordinator.withExclusiveAccess(for: sid) {
                try await managed.session.changeDirectory("/")
                for comp in comps {
                    do {
                        try await managed.session.changeDirectory(comp)
                    } catch {
                        if createParents {
                            try await managed.session.createDirectory(comp)
                            try await managed.session.changeDirectory(comp)
                        } else {
                            try? await managed.session.changeDirectory("/")
                            throw error
                        }
                    }
                }
                guard let volumeID = await managed.session.currentVolumeID else {
                    try? await managed.session.changeDirectory("/")
                    throw AfterTalkMCPError.invalidArgument("No AFP volume is open on session '\(sid)'.")
                }
                let dirID = await managed.session.directoryID
                let client = await managed.session.afpClient
                let written = try await ClassicMacAFPUnpackUploader.upload(
                    unpacked,
                    client: client,
                    volumeID: volumeID,
                    directoryID: dirID,
                    wrapMultipleRoots: wrapMultipleRoots,
                    clearHasBeenInitedOnAPPL: clearHasBeenInited
                )
                try? await managed.session.changeDirectory("/")
                return written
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
            if includeImage,
               let png = MacIconParser.encodePNG(rgba: Data(pict.rgba), width: pict.width, height: pict.height) {
                media.append(.image(png, mimeType: "image/png"))
            }
            let payload: Value = .object([
                "format": .string("pict"),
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

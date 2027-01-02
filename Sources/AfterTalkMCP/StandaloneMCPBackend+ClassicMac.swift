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
import ClassicMacFormats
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
            for (name, code) in [("file_type", ft), ("creator", cr)] where FourCharCode(exactly: code) == nil {
                throw AfterTalkMCPError.invalidArgument("'\(name)' must be exactly 4 Mac Roman characters (got '\(code)').")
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
        let resource = try await loadResource(target: target, type: resourceType, id: resourceID)
        var payload: [String: Value] = [
            "type": .string(resourceType),
            "id": .int(Int(resourceID)),
            "length": .int(resource.data.count),
        ]

        let answer: DecodedResourceAnswer?
        switch format.lowercased() {
        case "disasm":
            answer = DecodedResourceAnswer(code: Mac68KDisassembler.disassemble(
                resource.data, resourceType: resourceType, resourceID: resourceID
            ))
        case "auto", "media":
            answer = MacResourceDecoder.decode(
                type: resourceType,
                id: resourceID,
                data: resource.data,
                allResources: resource.siblings,
                pairedDataFork: resource.text
            ).map { DecodedResourceAnswer($0, type: resourceType) }
        default:
            answer = nil
        }
        if let answer {
            payload.merge(answer.fields) { _, new in new }
            return (.object(payload), answer.media)
        }

        switch format.lowercased() {
        case "text":
            let text = MacRomanCodec.decode(resource.data) ?? ""
            payload["text"] = .string(text.replacingOccurrences(of: "\r", with: "\n"))
        case "hex":
            payload["hex"] = .string(resource.data.map { $0.hex(2, uppercase: false) }.joined(separator: " "))
        default:
            payload["base64"] = .string(resource.data.base64EncodedString())
        }
        return (.object(payload), [])
    }

    /// Reads one resource and what its decoder needs: the text of the file for a `'styl'`, and the other resources
    /// beside it unless the file is on a server, where that would download all of them.
    private func loadResource(
        target: FileTarget,
        type: String,
        id: Int16
    ) async throws -> (data: Data, text: Data?, siblings: [ResourceFork.Resource]) {
        guard case .afp(let sid, let volume, let path) = target else {
            let file = try await extractClassicMacFile(target: target)
            return (
                try ResourceForkInspector.read(from: file.resourceFork, type: type, id: id).data,
                type == "styl" ? file.dataFork : nil,
                ResourceFork.parse(file.resourceFork) ?? []
            )
        }
        let (data, text) = try await withAFPVolume(sid, volume: volume) { session, volName in
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            return try await self.withRemoteParent(session: session, slashPath: normPath) { leaf -> (Data, Data?) in
                let bytes = try await ResourceForkInspector.readRemote(session: session, path: leaf, type: type, id: id).data
                let text = type == "styl" ? try? await session.download(leaf).dataFork : nil
                return (bytes, text)
            }
        }
        return (data, text, [])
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

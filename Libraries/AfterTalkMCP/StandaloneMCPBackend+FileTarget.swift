// StandaloneMCPBackend+FileTarget.swift
// AfterTalkMCP
//
// Unified FileTarget operations across live AFP shares, local host files,
// HFS disk images (.dsk/.img/.smi), and Classic Mac archives (.bin/.hqx/.sit),
// covering `afp_ls`, `afp_stat`, `afp_read_file`, `afp_write_file`,
// `afp_transfer`, and `afp_manage_entry`.

#if !os(WASI)
import Foundation
public import MCP
import AFPProtocol
import AFPSession
import ClassicMacArchives
import Shared
import Utilities

extension StandaloneMCPBackend {

    // MARK: - Unified FileTarget Operations (AFP, Local, Disk Image, Archive)

    public func listFiles(target: FileTarget, includeHidden: Bool) async throws -> Value {
        switch target {
        case .afp(let sid, let volume, let path):
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            let result = try await coordinator.withExclusiveAccess(for: sid) {
                try await self.withRemoteDirectory(session: managed.session, slashPath: normPath) {
                    try await managed.session.listDirectory(nil)
                }
            }
            let filtered = includeHidden ? result.items : result.items.filter { !($0.finderInfo?.finderFlags.contains(FinderFlags(rawValue: 0x4000)) ?? false) && !$0.name.hasPrefix(".") }
            let baseComps = MCPPathNormalizer.normalizeComponents(normPath, volumeName: volName)
            return .object([
                "kind": .string("afp"),
                "session_id": .string(sid),
                "volume": .string(volName),
                "path": .string(normPath),
                "hfs_path": .string(MCPPathNormalizer.hfsPath(volumeName: volName, components: baseComps, isDirectory: true)),
                "count": .int(filtered.count),
                "entries": .array(filtered.map { Self.encodeAFPFileInfo($0, volumeName: volName, parentComponents: baseComps) }),
            ])

        case .local(let rawPath):
            let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
            let url = URL(fileURLWithPath: expanded)
            let contents = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: includeHidden ? [] : [.skipsHiddenFiles]
            )
            let entries: [Value] = contents.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { item in
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let fi = MetadataPreserver.getFinderInfo(at: item.path)
                let rsrcLen = MetadataPreserver.readResourceFork(at: item.path)?.count ?? 0
                return .object([
                    "display_name": .string(item.lastPathComponent),
                    "raw_path": .string(item.path),
                    "is_directory": .bool(vals?.isDirectory ?? false),
                    "data_fork_bytes": .int(vals?.fileSize ?? 0),
                    "resource_fork_bytes": .int(rsrcLen),
                    "file_type": fi.map { .string($0.fileType.stringValue) } ?? .null,
                    "creator": fi.map { .string($0.creator.stringValue) } ?? .null,
                ])
            }
            return .object([
                "kind": .string("local"),
                "path": .string(expanded),
                "count": .int(entries.count),
                "entries": .array(entries),
            ])

        case .diskImage(let source, let innerPath):
            let imageData = try await loadRawDataFork(target: source)
            let volume = try HFSVolume.parse(imageData)
            let dirID = try resolveHFSDirectoryID(volume: volume, path: innerPath)
            let items = volume.contents(ofDirectoryID: dirID)
            let filtered = includeHidden ? items : items.filter { !$0.finderInfo.finderFlags.contains(FinderFlags(rawValue: 0x4000)) }
            var entries: [Value] = []
            for item in filtered {
                entries.append(.object([
                    "display_name": .string(item.name),
                    "node_id": .int(Int(item.nodeID)),
                    "is_directory": .bool(item.isDirectory),
                    "data_fork_bytes": .int(Int(item.dataForkLength)),
                    "resource_fork_bytes": .int(Int(item.resourceForkLength)),
                    "file_type": .string(item.finderInfo.fileType.stringValue),
                    "creator": .string(item.finderInfo.creator.stringValue),
                ]))
            }
            return .object([
                "kind": .string("disk_image"),
                "volume_name": .string(volume.volumeName),
                "path": .string(innerPath),
                "count": .int(entries.count),
                "entries": .array(entries),
            ])

        case .archive(let source, let innerPath):
            let archiveData = try await loadRawDataFork(target: source)
            if let sit = try? StuffItArchive.parse(archiveData) {
                let prefix = innerPath.map { MCPPathNormalizer.slashPath($0) }
                let matching = sit.entries.filter { entry in
                    guard let p = prefix, p != "/" else { return true }
                    let entryPath = entry.pathComponents.joined(separator: "/")
                    return entryPath.hasPrefix(p)
                }
                var entries: [Value] = []
                for e in matching {
                    let entryPath = e.pathComponents.joined(separator: "/")
                    entries.append(.object([
                        "path": .string(entryPath),
                        "display_name": .string(e.name),
                        "is_directory": .bool(e.isDirectory),
                        "data_fork_bytes": .int(e.dataUncompressedLength),
                        "resource_fork_bytes": .int(e.resourceUncompressedLength),
                        "file_type": .string(e.fileType.stringValue),
                        "creator": .string(e.creator.stringValue),
                    ]))
                }
                return .object([
                    "kind": .string("archive"),
                    "format": .string("stuffit"),
                    "count": .int(entries.count),
                    "entries": .array(entries),
                ])
            }
            let decoded = try decodeSingleFileArchive(archiveData)
            return .object([
                "kind": .string("archive"),
                "format": .string("single_file"),
                "count": .int(1),
                "entries": .array([
                    .object([
                        "display_name": .string(decoded.filename),
                        "is_directory": .bool(false),
                        "data_fork_bytes": .int(decoded.dataFork.count),
                        "resource_fork_bytes": .int(decoded.resourceFork.count),
                        "file_type": .string(decoded.fileType.stringValue),
                        "creator": .string(decoded.creator.stringValue),
                    ])
                ]),
            ])
        }
    }

    public func statFile(target: FileTarget, includeRecursiveSize: Bool) async throws -> Value {
        switch target {
        case .afp(let sid, let volume, let path):
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            let info = try await coordinator.withExclusiveAccess(for: sid) {
                try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    try await managed.session.getFileInfo(leaf)
                }
            }
            let comps = MCPPathNormalizer.normalizeComponents(normPath, volumeName: volName)
            var dict = Self.encodeAFPFileInfo(info, volumeName: volName, parentComponents: Array(comps.dropLast())).objectValue ?? [:]
            if includeRecursiveSize && info.isDirectory {
                let total = try await computeRecursiveAFPSize(session: managed.session, path: normPath)
                dict["recursive_total_bytes"] = .int(Int(total))
            }
            return .object(dict)

        case .local(let rawPath):
            let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
            let attrs = try FileManager.default.attributesOfItem(atPath: expanded)
            let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let fi = MetadataPreserver.getFinderInfo(at: expanded)
            let rsrc = MetadataPreserver.readResourceFork(at: expanded)
            return .object([
                "kind": .string("local"),
                "path": .string(expanded),
                "is_directory": .bool(isDir),
                "data_fork_bytes": .int(Int(size)),
                "resource_fork_bytes": .int(rsrc?.count ?? 0),
                "file_type": fi.map { .string($0.fileType.stringValue) } ?? .null,
                "creator": fi.map { .string($0.creator.stringValue) } ?? .null,
            ])

        case .diskImage, .archive:
            let file = try await extractClassicMacFile(target: target)
            return .object([
                "display_name": .string(file.filename),
                "is_directory": .bool(false),
                "data_fork_bytes": .int(file.dataFork.count),
                "resource_fork_bytes": .int(file.resourceFork.count),
                "file_type": .string(file.fileType.stringValue),
                "creator": .string(file.creator.stringValue),
            ])
        }
    }

    public func readFile(
        target: FileTarget,
        fork: String,
        encoding: String,
        offset: Int?,
        length: Int?
    ) async throws -> Value {
        let isResource = fork.lowercased() == "resource"
        let maxInline = min(2 * 1024 * 1024, max(1, length ?? (256 * 1024)))
        let startOffset = max(0, offset ?? 0)

        let rawData: Data
        let fileType: String?

        switch target {
        case .afp(let sid, let volume, let path):
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            let (data, fType) = try await coordinator.withExclusiveAccess(for: sid) { () -> (Data, String?) in
                try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    let info = try await managed.session.getFileInfo(leaf)
                    let forkLen = isResource ? info.resourceForkLength : info.dataForkLength
                    if forkLen <= 0 {
                        return (Data(), info.finderInfo?.fileType.stringValue)
                    }
                    if isResource {
                        let readLen = Int32(min(Int64(maxInline), max(0, forkLen - Int64(startOffset))))
                        let bytes = readLen > 0
                            ? try await managed.session.readResourceForkRange(leaf, offset: Int32(startOffset), length: readLen)
                            : Data()
                        return (bytes, info.finderInfo?.fileType.stringValue)
                    } else {
                        let downloaded = try await managed.session.download(leaf)
                        let sliceEnd = min(downloaded.dataFork.count, startOffset + maxInline)
                        let bytes = startOffset < downloaded.dataFork.count ? downloaded.dataFork.subdata(in: startOffset..<sliceEnd) : Data()
                        return (bytes, info.finderInfo?.fileType.stringValue)
                    }
                }
            }
            rawData = data
            fileType = fType

        default:
            let file = try await extractClassicMacFile(target: target)
            let full = isResource ? file.resourceFork : file.dataFork
            let end = min(full.count, startOffset + maxInline)
            rawData = startOffset < full.count ? full.subdata(in: startOffset..<end) : Data()
            fileType = file.finderInfo.fileType.stringValue
        }

        let lowerEnc = encoding.lowercased()
        let shouldDecodeText: Bool
        if lowerEnc == "base64" {
            shouldDecodeText = false
        } else if lowerEnc == "macroman" || lowerEnc == "utf8" {
            shouldDecodeText = true
        } else {
            shouldDecodeText = !isResource && (fileType == "TEXT" || Self.looksLikeText(rawData))
        }

        var out: [String: Value] = [
            "fork": .string(isResource ? "resource" : "data"),
            "offset": .int(startOffset),
            "bytes_read": .int(rawData.count),
            "file_type": fileType.map { .string($0) } ?? .null,
        ]
        if shouldDecodeText {
            let decoded: String
            if lowerEnc == "utf8", let u = String(data: rawData, encoding: .utf8) {
                decoded = u
            } else {
                decoded = MacRomanCodec.decode(rawData) ?? String(decoding: rawData, as: UTF8.self)
            }
            let normalizedNewlines = decoded.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            out["encoding"] = .string(lowerEnc == "utf8" ? "utf8" : "macroman")
            out["text"] = .string(normalizedNewlines)
        } else {
            out["encoding"] = .string("base64")
            out["base64"] = .string(rawData.base64EncodedString())
        }
        return .object(out)
    }

    public func writeFile(
        sessionID: String,
        volume: String?,
        path: String,
        content: String,
        encoding: String,
        fileType: String?,
        creator: String?,
        overwrite: Bool,
        createParents: Bool
    ) async throws -> Value {
        let managed = try await requireSession(sessionID, ensuringVolume: volume)
        let volName = await managed.session.volumeName ?? volume ?? ""
        let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)

        let bytes: Data
        switch encoding.lowercased() {
        case "base64":
            guard let decoded = Data(base64Encoded: content) else {
                throw AfterTalkMCPError.invalidArgument("Invalid base64 content.")
            }
            bytes = decoded
        case "utf8":
            bytes = Data(content.utf8)
        default:
            let crText = content.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            bytes = MacRomanCodec.encode(crText) ?? Data(crText.utf8)
        }

        let resolvedFinderInfo: FinderInfo?
        if fileType != nil || creator != nil {
            var fi = FinderInfo()
            fi.fileType = FourCharCode(fileType ?? "TEXT")
            fi.creator = FourCharCode(creator ?? "ttxt")
            resolvedFinderInfo = fi
        } else if encoding.lowercased() != "base64" {
            var fi = FinderInfo()
            fi.fileType = FourCharCode("TEXT")
            fi.creator = FourCharCode("ttxt")
            resolvedFinderInfo = fi
        } else {
            resolvedFinderInfo = nil
        }

        return try await coordinator.withExclusiveAccess(for: sessionID) {
            try await self.withRemoteParent(session: managed.session, slashPath: normPath, createParents: createParents) { leaf in
                if overwrite {
                    try? await managed.session.delete(leaf)
                }
                try await managed.session.upload(bytes, resourceFork: Data(), finderInfo: resolvedFinderInfo, to: leaf)
            }
            return .object([
                "session_id": .string(sessionID),
                "path": .string(normPath),
                "bytes_written": .int(bytes.count),
                "file_type": resolvedFinderInfo.map { .string($0.fileType.stringValue) } ?? .null,
                "creator": resolvedFinderInfo.map { .string($0.creator.stringValue) } ?? .null,
            ])
        }
    }

    public func transferFile(
        source: FileTarget,
        destination: FileTarget,
        preserveMetadata: Bool,
        createParents: Bool,
        clearHasBeenInited: Bool,
        progress: MCPProgressReporter? = nil
    ) async throws -> Value {
        let directionLabel: String
        switch destination {
        case .afp: directionLabel = "to_afp"
        case .local: directionLabel = "to_local"
        case .diskImage, .archive:
            throw AfterTalkMCPError.invalidArgument("Destination must be 'afp' or 'local'. Use mac_encode_archive to write .bin/.hqx.")
        }

        let transferID = await transferTracker.begin(
            direction: directionLabel,
            source: describeFileTarget(source),
            destination: describeFileTarget(destination),
            totalBytes: 0,
            phase: "extracting"
        )

        do {
            if let progress {
                await progress(0, nil, "Extracting source \(describeFileTarget(source))")
            }

            let downloadBridge: MCPAFPProgressBridge?
            if case .afp = source {
                downloadBridge = MCPAFPProgressBridge(
                    transferID: transferID,
                    phaseLabel: "downloading",
                    tracker: transferTracker,
                    reporter: progress
                )
            } else {
                downloadBridge = nil
            }

            let classicFile = try await extractClassicMacFile(target: source, progressHandler: downloadBridge)
            var finderInfo = preserveMetadata ? classicFile.finderInfo : FinderInfo()
            if clearHasBeenInited && finderInfo.fileType.stringValue == "APPL" {
                finderInfo.finderFlags.remove(.hasBeenInited)
            }
            let finalFinderInfo = finderInfo
            let rsrcToWrite = preserveMetadata ? classicFile.resourceFork : Data()
            let totalBytes = Int64(classicFile.dataFork.count + rsrcToWrite.count)

            switch destination {
            case .afp(let sid, let volume, let rawPath):
                let managed = try await requireSession(sid, ensuringVolume: volume)
                let volName = await managed.session.volumeName ?? volume ?? ""
                let normPath = MCPPathNormalizer.slashPath(rawPath, volumeName: volName)
                let finalPath = normPath == "/" ? classicFile.filename : normPath

                await transferTracker.update(
                    transferID: transferID,
                    bytesTransferred: 0,
                    totalBytes: totalBytes,
                    phase: "uploading",
                    forceNotify: true
                )
                if let progress {
                    await progress(0, Double(totalBytes), "Uploading \(finalPath) (\(totalBytes) bytes)")
                }

                let uploadBridge = MCPAFPProgressBridge(
                    transferID: transferID,
                    phaseLabel: "uploading",
                    tracker: transferTracker,
                    reporter: progress
                )

                let payload: Value = try await coordinator.withExclusiveAccess(for: sid) {
                    try await self.withRemoteParent(session: managed.session, slashPath: finalPath, createParents: createParents) { leaf in
                        try? await managed.session.delete(leaf)
                        try await managed.session.upload(
                            classicFile.dataFork,
                            resourceFork: rsrcToWrite,
                            finderInfo: preserveMetadata ? finalFinderInfo : nil,
                            to: leaf,
                            progress: uploadBridge
                        )
                    }
                    return .object([
                        "transfer_id": .string(transferID),
                        "direction": .string("to_afp"),
                        "session_id": .string(sid),
                        "destination_path": .string(finalPath),
                        "data_fork_bytes": .int(classicFile.dataFork.count),
                        "resource_fork_bytes": .int(rsrcToWrite.count),
                        "file_type": .string(finalFinderInfo.fileType.stringValue),
                        "creator": .string(finalFinderInfo.creator.stringValue),
                    ])
                }

                await transferTracker.complete(transferID: transferID, finalBytes: totalBytes)
                if let progress {
                    await progress(Double(totalBytes), Double(totalBytes), "Completed upload of \(finalPath)")
                }
                return payload

            case .local(let rawPath):
                let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
                let dstURL = URL(fileURLWithPath: expanded)
                await transferTracker.update(
                    transferID: transferID,
                    bytesTransferred: 0,
                    totalBytes: totalBytes,
                    phase: "writing_local",
                    forceNotify: true
                )
                if createParents {
                    try FileManager.default.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
                try classicFile.dataFork.write(to: dstURL, options: .atomic)
                if preserveMetadata {
                    #if os(macOS)
                    if !classicFile.resourceFork.isEmpty {
                        let rsrcPath = expanded + "/..namedfork/rsrc"
                        try? classicFile.resourceFork.write(to: URL(fileURLWithPath: rsrcPath))
                    }
                    MetadataPreserver.setFinderInfo(finderInfo, at: expanded)
                    #elseif os(Linux)
                    if !classicFile.resourceFork.isEmpty || finderInfo.fileType.value != 0 {
                        try? MetadataPreserver.writeResourceFork(classicFile.resourceFork, at: expanded, finderInfo: finderInfo)
                    }
                    #endif
                }
                await transferTracker.complete(transferID: transferID, finalBytes: totalBytes)
                if let progress {
                    await progress(Double(totalBytes), Double(totalBytes), "Completed transfer to \(expanded)")
                }
                return .object([
                    "transfer_id": .string(transferID),
                    "direction": .string("to_local"),
                    "destination_path": .string(expanded),
                    "data_fork_bytes": .int(classicFile.dataFork.count),
                    "resource_fork_bytes": .int(rsrcToWrite.count),
                    "file_type": .string(finderInfo.fileType.stringValue),
                    "creator": .string(finderInfo.creator.stringValue),
                ])

            case .diskImage, .archive:
                throw AfterTalkMCPError.invalidArgument("Destination must be 'afp' or 'local'. Use mac_encode_archive to write .bin/.hqx.")
            }
        } catch {
            await transferTracker.fail(transferID: transferID, error: error.localizedDescription)
            throw error
        }
    }

    public func manageEntry(
        sessionID: String,
        action: String,
        path: String,
        destination: String?,
        volume: String?,
        recursive: Bool
    ) async throws -> Value {
        let managed = try await requireSession(sessionID, ensuringVolume: volume)
        let volName = await managed.session.volumeName ?? volume ?? ""
        let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)

        return try await coordinator.withExclusiveAccess(for: sessionID) {
            switch action.lowercased() {
            case "mkdir":
                try await self.withRemoteParent(session: managed.session, slashPath: normPath, createParents: true) { leaf in
                    try await managed.session.createDirectory(leaf)
                }
                return .object(["action": .string("mkdir"), "path": .string(normPath), "ok": .bool(true)])

            case "rename", "move":
                guard let dest = destination, !dest.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'destination' is required for \(action).")
                }
                let normDest = MCPPathNormalizer.slashPath(dest, volumeName: volName)
                let srcComps = normPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                let dstComps = normDest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                if srcComps.dropLast() == dstComps.dropLast(), let sLeaf = srcComps.last, let dLeaf = dstComps.last {
                    try await self.withRemoteParent(session: managed.session, slashPath: normPath) { _ in
                        try await managed.session.rename(from: sLeaf, to: dLeaf)
                    }
                } else {
                    let downloaded = try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                        try await managed.session.download(leaf)
                    }
                    try await self.withRemoteParent(session: managed.session, slashPath: normDest, createParents: true) { leaf in
                        try await managed.session.upload(
                            downloaded.dataFork,
                            resourceFork: downloaded.resourceFork,
                            finderInfo: downloaded.finderInfo,
                            to: leaf
                        )
                    }
                    try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                        try await managed.session.delete(leaf)
                    }
                }
                return .object(["action": .string(action), "from": .string(normPath), "to": .string(normDest), "ok": .bool(true)])

            case "copy":
                guard let dest = destination, !dest.isEmpty else {
                    throw AfterTalkMCPError.invalidArgument("'destination' is required for copy.")
                }
                let normDest = MCPPathNormalizer.slashPath(dest, volumeName: volName)
                let downloaded = try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    try await managed.session.download(leaf)
                }
                try await self.withRemoteParent(session: managed.session, slashPath: normDest, createParents: true) { leaf in
                    try await managed.session.upload(
                        downloaded.dataFork,
                        resourceFork: downloaded.resourceFork,
                        finderInfo: downloaded.finderInfo,
                        to: leaf
                    )
                }
                return .object(["action": .string("copy"), "from": .string(normPath), "to": .string(normDest), "ok": .bool(true)])

            case "delete":
                if recursive {
                    try await self.deleteRecursiveAFP(session: managed.session, path: normPath)
                } else {
                    try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                        try await managed.session.delete(leaf)
                    }
                }
                return .object(["action": .string("delete"), "path": .string(normPath), "recursive": .bool(recursive), "ok": .bool(true)])

            default:
                throw AfterTalkMCPError.invalidArgument("Unknown manage_entry action '\(action)'.")
            }
        }
    }

    // MARK: - Internal FileTarget & AFP Helpers

    func loadRawDataFork(target: FileTarget) async throws -> Data {
        switch target {
        case .local(let rawPath):
            let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
            return try Data(contentsOf: URL(fileURLWithPath: expanded))
        case .afp(let sid, let volume, let path):
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            return try await coordinator.withExclusiveAccess(for: sid) {
                try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    try await managed.session.download(leaf).dataFork
                }
            }
        case .diskImage, .archive:
            return try await extractClassicMacFile(target: target).dataFork
        }
    }

    func extractClassicMacFile(
        target: FileTarget,
        progressHandler: (any ProgressHandler)? = nil
    ) async throws -> ClassicMacFile {
        switch target {
        case .afp(let sid, let volume, let path):
            let managed = try await requireSession(sid, ensuringVolume: volume)
            let volName = await managed.session.volumeName ?? volume ?? ""
            let normPath = MCPPathNormalizer.slashPath(path, volumeName: volName)
            let dl = try await coordinator.withExclusiveAccess(for: sid) {
                try await self.withRemoteParent(session: managed.session, slashPath: normPath) { leaf in
                    try await managed.session.download(leaf, progress: progressHandler)
                }
            }
            let fi = dl.finderInfo ?? FinderInfo()
            return ClassicMacFile(
                filename: dl.name,
                fileType: fi.fileType,
                creator: fi.creator,
                finderFlags: fi.finderFlags,
                dataFork: dl.dataFork,
                resourceFork: dl.resourceFork
            )

        case .local(let rawPath):
            let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
            let url = URL(fileURLWithPath: expanded)
            let data = try Data(contentsOf: url)
            let rsrc = MetadataPreserver.readResourceFork(at: expanded) ?? Data()
            var fi = MetadataPreserver.getFinderInfo(at: expanded) ?? FinderInfo()
            if fi.fileType.value == 0, !url.pathExtension.isEmpty {
                fi.fileType = FourCharCode.fromExtension(url.pathExtension)
                fi.creator = FourCharCode.simpleText
            }
            return ClassicMacFile(
                filename: url.lastPathComponent,
                fileType: fi.fileType,
                creator: fi.creator,
                finderFlags: fi.finderFlags,
                dataFork: data,
                resourceFork: rsrc
            )

        case .diskImage(let source, let innerPath):
            let imgData = try await loadRawDataFork(target: source)
            let vol = try HFSVolume.parse(imgData)
            let item = try resolveHFSItem(volume: vol, path: innerPath)
            return try vol.extractFile(item)

        case .archive(let source, let innerPath):
            let archData = try await loadRawDataFork(target: source)
            if let sit = try? StuffItArchive.parse(archData) {
                let entry: StuffItEntry?
                if let p = innerPath, !p.isEmpty, p != "/" {
                    let norm = MCPPathNormalizer.slashPath(p)
                    entry = sit.entries.first { e in
                        guard !e.isDirectory else { return false }
                        let ePath = e.pathComponents.joined(separator: "/")
                        return ePath == norm || e.name == norm
                    }
                } else {
                    entry = sit.entries.first { !$0.isDirectory }
                }
                guard let match = entry else {
                    throw AfterTalkMCPError.invalidArgument("Archive entry '\(innerPath ?? "")' not found in StuffIt archive.")
                }
                return try sit.extract(match)
            }
            return try decodeSingleFileArchive(archData)
        }
    }

    func withRemoteDirectory<T>(
        session: AFPSession,
        slashPath: String,
        body: () async throws -> T
    ) async throws -> T {
        let comps = slashPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        try await session.changeDirectory("/")
        for comp in comps {
            try await session.changeDirectory(comp)
        }
        do {
            let value = try await body()
            try? await session.changeDirectory("/")
            return value
        } catch {
            try? await session.changeDirectory("/")
            throw error
        }
    }

    func withRemoteParent<T>(
        session: AFPSession,
        slashPath: String,
        createParents: Bool = false,
        body: (String) async throws -> T
    ) async throws -> T {
        let comps = slashPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let leaf = comps.last else {
            throw AfterTalkMCPError.invalidArgument("Path '\(slashPath)' must specify a file or folder name.")
        }
        try await session.changeDirectory("/")
        for comp in comps.dropLast() {
            do {
                try await session.changeDirectory(comp)
            } catch {
                if createParents {
                    try await session.createDirectory(comp)
                    try await session.changeDirectory(comp)
                } else {
                    try? await session.changeDirectory("/")
                    throw error
                }
            }
        }
        do {
            let value = try await body(leaf)
            try? await session.changeDirectory("/")
            return value
        } catch {
            try? await session.changeDirectory("/")
            throw error
        }
    }

    private func describeFileTarget(_ target: FileTarget) -> String {
        switch target {
        case .afp(let sid, let vol, let path):
            return "afp://\(sid)/\(vol ?? "")/\(path)"
        case .local(let path):
            return path
        case .diskImage(let src, let path):
            return "\(describeFileTarget(src))::\(path)"
        case .archive(let src, let path):
            return "\(describeFileTarget(src))!\(path ?? "")"
        }
    }

    private func decodeSingleFileArchive(_ data: Data) throws -> ClassicMacFile {
        if let hqx = try? BinHex4.decode(data) { return hqx }
        if let bin = try? MacBinary.decode(data) { return bin }
        throw AfterTalkMCPError.invalidArgument("Data is not a recognized StuffIt (.sit), BinHex 4.0 (.hqx), or MacBinary (.bin) archive.")
    }

    private func resolveHFSDirectoryID(volume: HFSVolume, path: String) throws -> UInt32 {
        let comps = MCPPathNormalizer.normalizeComponents(path, volumeName: volume.volumeName)
        var dirID = HFSVolume.rootDirectoryID
        for comp in comps {
            let children = volume.contents(ofDirectoryID: dirID)
            guard let match = children.first(where: { $0.isDirectory && $0.name.caseInsensitiveCompare(comp) == .orderedSame }) else {
                throw AfterTalkMCPError.invalidArgument("Folder '\(comp)' not found in HFS disk image '\(volume.volumeName)'.")
            }
            dirID = match.nodeID
        }
        return dirID
    }

    private func resolveHFSItem(volume: HFSVolume, path: String) throws -> HFSCatalogItem {
        let comps = MCPPathNormalizer.normalizeComponents(path, volumeName: volume.volumeName)
        guard let last = comps.last else {
            throw AfterTalkMCPError.invalidArgument("Provide a file path inside disk image '\(volume.volumeName)'.")
        }
        var dirID = HFSVolume.rootDirectoryID
        for comp in comps.dropLast() {
            let children = volume.contents(ofDirectoryID: dirID)
            guard let match = children.first(where: { $0.isDirectory && $0.name.caseInsensitiveCompare(comp) == .orderedSame }) else {
                throw AfterTalkMCPError.invalidArgument("Folder '\(comp)' not found in disk image.")
            }
            dirID = match.nodeID
        }
        let children = volume.contents(ofDirectoryID: dirID)
        guard let file = children.first(where: { $0.name.caseInsensitiveCompare(last) == .orderedSame }) else {
            throw AfterTalkMCPError.invalidArgument("File '\(last)' not found in disk image.")
        }
        return file
    }

    private func deleteRecursiveAFP(session: AFPSession, path: String) async throws {
        let info = try await withRemoteParent(session: session, slashPath: path) { leaf in
            try await session.getFileInfo(leaf)
        }
        if info.isDirectory {
            let listing = try await withRemoteDirectory(session: session, slashPath: path) {
                try await session.listDirectory(nil)
            }
            for child in listing.items {
                try await deleteRecursiveAFP(session: session, path: "\(path)/\(child.name)")
            }
        }
        try await withRemoteParent(session: session, slashPath: path) { leaf in
            try await session.delete(leaf)
        }
    }

    private func computeRecursiveAFPSize(session: AFPSession, path: String) async throws -> Int64 {
        let listing = try await withRemoteDirectory(session: session, slashPath: path) {
            try await session.listDirectory(nil)
        }
        var total: Int64 = 0
        for item in listing.items {
            if item.isDirectory {
                total += try await computeRecursiveAFPSize(session: session, path: "\(path)/\(item.name)")
            } else {
                total += item.dataForkLength + item.resourceForkLength
            }
        }
        return total
    }

    static func encodeAFPFileInfo(_ info: AFPFileInfo, volumeName: String, parentComponents: [String]) -> Value {
        let comps = parentComponents + [info.name]
        return .object([
            "display_name": .string(info.name),
            "raw_path": .string(comps.joined(separator: "/")),
            "hfs_path": .string(MCPPathNormalizer.hfsPath(volumeName: volumeName, components: comps, isDirectory: info.isDirectory)),
            "node_id": .int(Int(info.nodeID)),
            "is_directory": .bool(info.isDirectory),
            "data_fork_bytes": .int(Int(info.dataForkLength)),
            "resource_fork_bytes": .int(Int(info.resourceForkLength)),
            "file_type": info.finderInfo.map { .string($0.fileType.stringValue) } ?? .null,
            "creator": info.finderInfo.map { .string($0.creator.stringValue) } ?? .null,
            "finder_flags": info.finderInfo.map { .int(Int($0.finderFlags.rawValue)) } ?? .null,
            "is_invisible": .bool(info.finderInfo?.finderFlags.contains(FinderFlags(rawValue: 0x4000)) ?? false),
            "creation_date": info.creationDate.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
            "modification_date": info.modificationDate.map { .string(ISO8601DateFormatter().string(from: $0)) } ?? .null,
        ])
    }

    private static func looksLikeText(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let sample = data.prefix(512)
        var bad = 0
        for b in sample {
            if b == 0 { return false }
            if b < 0x09 || (b > 0x0D && b < 0x20) { bad += 1 }
        }
        return bad * 10 < sample.count
    }
}
#endif

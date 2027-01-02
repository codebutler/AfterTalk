// StandaloneMCPBackend+Archives.swift
// AfterTalkMCP
//
// Packs classic Mac files (`mac_encode_archive`) and unpacks archives (`mac_unpack_archive`).

#if !os(WASI)
import Foundation
public import MCP
import AFPProtocol
import AFPSession
import AfterTalkClient
import ClassicMacArchives
import Shared
import ClassicMacFormats
import Utilities

extension StandaloneMCPBackend {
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

        var response = Self.describe(unpacked, isDryRun: effectiveDryRun)
        guard !effectiveDryRun, let destination else {
            return .object(response)
        }

        switch destination {
        case .local(let rawPath):
            let expanded = try resolveLocalPath(rawPath)
            let summary = try ClassicMacLocalUnpackWriter.write(
                unpacked,
                to: URL(fileURLWithPath: expanded, isDirectory: true),
                wrapMultipleRoots: wrapMultipleRoots,
                isDownloaded: source.isOnServer
            )
            response["destination_kind"] = .string("local")
            response["destination_path"] = .string(expanded)
            Self.addSummary(summary, to: &response)

        case .afp(let sid, let volume, let rawPath):
            let (normPath, summary) = try await uploadUnpacked(
                unpacked,
                sessionID: sid,
                volume: volume,
                rawPath: rawPath,
                wrapMultipleRoots: wrapMultipleRoots,
                createParents: createParents
            )
            response["destination_kind"] = .string("afp")
            response["session_id"] = .string(sid)
            response["destination_path"] = .string(normPath)
            Self.addSummary(summary, to: &response)

        case .diskImage, .archive:
            throw AfterTalkMCPError.invalidArgument("Destination for mac_unpack_archive must be an 'afp' or 'local' FileTarget.")
        }
        return .object(response)
    }

    /// The layers that were peeled off an archive, and the files and folders inside it.
    private static func describe(_ unpacked: ClassicMacUnpackResult, isDryRun: Bool) -> [String: Value] {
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

        return [
            "dry_run": .bool(isDryRun),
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
    }

    private static func addSummary(_ summary: ClassicMacUnpackWriteSummary, to response: inout [String: Value]) {
        response["created_roots"] = .array(summary.rootNames.map { .string($0) })
        response["files_written"] = .int(summary.filesWritten)
        response["directories_created"] = .int(summary.directoriesCreated)
    }

    /// Writes unpacked files into a folder of a server, and returns the folder's path in the form this server uses.
    private func uploadUnpacked(
        _ unpacked: ClassicMacUnpackResult,
        sessionID: String,
        volume: String?,
        rawPath: String,
        wrapMultipleRoots: Bool,
        createParents: Bool
    ) async throws -> (path: String, summary: ClassicMacUnpackWriteSummary) {
        try await withAFPVolume(sessionID, volume: volume) { session, volName -> (String, ClassicMacUnpackWriteSummary) in
            let normPath = MCPPathNormalizer.slashPath(rawPath, volumeName: volName)
            try await session.changeDirectory("/")
            for comp in Self.components(of: normPath) {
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
                throw AfterTalkMCPError.invalidArgument("No AFP volume is open on session '\(sessionID)'.")
            }
            let written = try await ClassicMacAFPUnpackUploader.upload(
                unpacked,
                client: await session.afpClient,
                volumeID: volumeID,
                directoryID: await session.directoryID,
                wrapMultipleRoots: wrapMultipleRoots
            )
            try? await session.changeDirectory("/")
            return (normPath, written)
        }
    }
}
#endif

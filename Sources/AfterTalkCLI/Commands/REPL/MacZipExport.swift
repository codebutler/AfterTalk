// MacZipExport.swift
// AfterTalkCLI
//
// Puts remote files and folders into a macOS .zip archive, for `get --zip`.

import ArgumentParser
import AFPProtocol
import AFPSession
import ClassicMacArchives
import Foundation
import Shared
import ClassicMacFormats

/// Copies files and folders of an AFP server into a macOS `.zip` and counts what went in.
final class MacZipExport {
    private let writer: MacZipFileWriter
    private var fileCount = 0
    private var folderCount = 0
    private var sidecarCount = 0
    private var dataBytes: Int64 = 0
    private var resourceBytes: Int64 = 0
    /// Items that are not in the archive: folders nested too deep, and names no file can have.
    private(set) var skipped: [String] = []

    init(writer: MacZipFileWriter) {
        self.writer = writer
    }

    var summary: String {
        let rsrcInfo = resourceBytes > 0 ? " +\(REPLHelpers.formatSize(resourceBytes)) rsrc" : ""
        let adNote = sidecarCount > 0 ? ", \(sidecarCount) __MACOSX sidecar\(sidecarCount == 1 ? "" : "s")" : ""
        return "\(fileCount) file\(fileCount == 1 ? "" : "s"), \(folderCount) folder\(folderCount == 1 ? "" : "s"), "
            + "\(REPLHelpers.formatSize(dataBytes))\(rsrcInfo) -> \(REPLHelpers.formatSize(writer.bytesWritten))\(adNote)"
    }

    /// Adds a single file, which becomes the whole archive.
    func addFile(_ path: AFPPath, info: AFPFileInfo, named name: String, state: CLIState) async throws {
        let result = try await state.downloadFile(path)
        try append(
            info, at: [name], dataFork: result.data, resourceFork: result.resourceFork,
            finderInfo: result.finderInfo ?? info.finderInfo
        )
    }

    /// Adds a folder with everything in it.
    func addFolder(_ info: AFPFileInfo, named name: String, state: CLIState) async throws {
        let client = await state.afpClient
        guard let volumeID = await state.currentVolumeID else {
            throw ValidationError("No AFP volume is currently open.")
        }
        var visited: Set<UInt32> = [info.nodeID]
        var limit = AFPTreeLimit()
        try append(folder: info, at: [name])
        try await addContents(
            ofDirectory: info.nodeID, at: [name], depth: 0,
            client: client, volumeID: volumeID, visited: &visited, limit: &limit
        )
    }

    private func addContents(
        ofDirectory directoryID: UInt32,
        at prefix: [String],
        depth: Int,
        client: AFPClient,
        volumeID: UInt16,
        visited: inout Set<UInt32>,
        limit: inout AFPTreeLimit
    ) async throws {
        guard depth < 64 else {
            skipped.append(prefix.joined(separator: "/") + "/…")
            return
        }
        let children = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
        try limit.count(items: children.count)
        var folderNames: Set<String> = []
        for child in children {
            guard var safeComp = Get.sanitizeLocalComponent(AFPPath(components: [child.name]).localName)
                .map(MacZipEntry.component(named:)) else {
                skipped.append((prefix + [child.name]).joined(separator: "/"))
                continue
            }
            if child.isDirectory { safeComp = MacZipEntry.folderComponent(safeComp, taken: &folderNames) }
            let components = prefix + [safeComp]
            // The archive's directory, with all paths, stays in memory until the end.
            try limit.count(path: components.joined(separator: "/"))
            if child.isDirectory {
                guard visited.insert(child.nodeID).inserted else { continue }
                try append(folder: child, at: components)
                try await addContents(
                    ofDirectory: child.nodeID, at: components, depth: depth + 1,
                    client: client, volumeID: volumeID, visited: &visited, limit: &limit
                )
            } else {
                func readFork(resourceFork: Bool) async throws -> Data {
                    try await AFPSession.readWholeFork(
                        client: client,
                        volumeID: volumeID,
                        directoryID: directoryID,
                        path: child.name,
                        resourceFork: resourceFork,
                        size: resourceFork ? child.resourceForkLength : child.dataForkLength
                    )
                }
                try append(
                    child, at: components,
                    dataFork: try await readFork(resourceFork: false),
                    resourceFork: try await readFork(resourceFork: true),
                    finderInfo: child.finderInfo
                )
            }
        }
    }

    private func append(folder info: AFPFileInfo, at components: [String]) throws {
        try append(MacZipEntry(
            pathComponents: components,
            isDirectory: true,
            finderInfo: info.finderInfo,
            creationDate: info.creationDate,
            modificationDate: info.modificationDate
        ))
        folderCount += 1
    }

    private func append(
        _ info: AFPFileInfo,
        at components: [String],
        dataFork: Data,
        resourceFork: Data,
        finderInfo: FinderInfo?
    ) throws {
        try append(MacZipEntry(
            pathComponents: components,
            isDirectory: false,
            dataFork: dataFork,
            resourceFork: resourceFork,
            finderInfo: finderInfo,
            creationDate: info.creationDate,
            modificationDate: info.modificationDate
        ))
        fileCount += 1
        dataBytes += Int64(dataFork.count)
        resourceBytes += Int64(resourceFork.count)
    }

    private func append(_ entry: MacZipEntry) throws {
        try writer.append(entry)
        if entry.needsAppleDoubleSidecar { sidecarCount += 1 }
    }
}

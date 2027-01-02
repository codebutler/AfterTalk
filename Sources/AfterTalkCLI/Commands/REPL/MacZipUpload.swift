// MacZipUpload.swift
// AfterTalkCLI
//
// Unpacks a macOS .zip archive onto an AFP server, for `put`.

import ArgumentParser
import AFPProtocol
import AFPSession
import AfterTalkClient
import ClassicMacArchives
import Foundation
import Shared
import ClassicMacFormats
import Utilities

/// Makes the files and folders of a macOS `.zip` on an AFP server and counts them.
final class MacZipUpload {
    private let client: AFPClient
    private let volumeID: UInt16
    private let chunkSize: Int

    private var dirIDMap: [[String]: UInt32]
    private var dirRecordMap: [[String]: (parentID: UInt32, name: String)] = [:]
    private var foldersToRestore: [MacZipEntry] = []
    /// Different names can become the same once they are cut to 31 characters, so each folder keeps
    /// track of its names. What is in the folder already counts too.
    private var usedNames: [UInt32: Set<String>] = [:]

    private var fileCount = 0
    private var folderCount = 0
    private var dataBytes: Int64 = 0
    private var resourceBytes: Int64 = 0

    /// - Parameters:
    ///   - directoryID: The folder to unpack into.
    ///   - rootName: A folder inside it to use instead, made if it isn't there. Empty for none.
    init(client: AFPClient, volumeID: UInt16, directoryID: UInt32, rootName: String) async throws {
        self.client = client
        self.volumeID = volumeID
        let baseDirID: UInt32
        if rootName.isEmpty {
            baseDirID = directoryID
        } else if let existing = await Self.folder(named: rootName, in: directoryID, volumeID: volumeID, client: client) {
            baseDirID = existing
        } else {
            baseDirID = try await client.createDirectory(volumeID: volumeID, directoryID: directoryID, name: rootName)
        }
        dirIDMap = [[]: baseDirID]
        chunkSize = max(1, await client.maximumWriteSize)
    }

    var summary: String {
        let rsrcInfo = resourceBytes > 0 ? " +\(REPLHelpers.formatSize(resourceBytes)) rsrc" : ""
        return "\(fileCount) file\(fileCount == 1 ? "" : "s"), \(folderCount) folder\(folderCount == 1 ? "" : "s"), "
            + "\(REPLHelpers.formatSize(dataBytes))\(rsrcInfo)"
    }

    func add(_ entry: MacZipEntry) async throws {
        try Task.checkCancellation()
        if entry.isDirectory {
            _ = try await ensureRemoteDir(entry.pathComponents)
            folderCount += 1
            if entry.hasFinderInfoOrDates { foldersToRestore.append(entry) }
        } else {
            try await addFile(entry)
        }
    }

    /// Gives the folders their Finder information and dates. Comes last, because writing into a
    /// folder changes its date, and deepest first.
    func restoreFolderInfo() async throws {
        for entry in foldersToRestore.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
            guard let record = dirRecordMap[entry.pathComponents] else { continue }
            try await restoreInfo(of: entry, in: record.parentID, name: record.name)
        }
    }

    private func addFile(_ entry: MacZipEntry) async throws {
        let parentID = try await ensureRemoteDir(Array(entry.pathComponents.dropLast()))
        var used = try await namesInUse(in: parentID)
        let remoteFileName = ClassicMacAFPUnpackUploader.uniqueRemoteName(base: entry.name, usedLowercased: &used)
        usedNames[parentID] = used
        // Not stopped halfway: whether the server has made the file would be unknown.
        try await Task { [client, volumeID] in
            try await client.createFile(volumeID: volumeID, directoryID: parentID, name: remoteFileName)
        }.value

        do {
            try Task.checkCancellation()
            for (isRes, forkData) in [(false, entry.dataFork), (true, entry.resourceFork)] where !forkData.isEmpty {
                try await write(forkData, toResourceFork: isRes, of: remoteFileName, in: parentID)
            }
            if entry.hasFinderInfoOrDates {
                try await restoreInfo(of: entry, in: parentID, name: remoteFileName)
            }
        } catch {
            // Half a file must not pass for the whole one.
            await Task { [client, volumeID] in
                try? await client.delete(volumeID: volumeID, directoryID: parentID, path: remoteFileName)
            }.value
            throw error
        }

        fileCount += 1
        dataBytes += Int64(entry.dataFork.count)
        resourceBytes += Int64(entry.resourceFork.count)
    }

    private func write(_ forkData: Data, toResourceFork isRes: Bool, of remoteFileName: String, in parentID: UInt32) async throws {
        let forkRef = try await client.openFork(
            volumeID: volumeID,
            directoryID: parentID,
            path: remoteFileName,
            resourceFork: isRes,
            accessMode: .write
        )
        do {
            var offset = 0
            while offset < forkData.count {
                let end = min(offset + chunkSize, forkData.count)
                let chunk = forkData.subdata(in: offset..<end)
                // A server may store less than it was sent; `writeExt` sends the rest again.
                _ = try await client.writeExt(forkRefNum: forkRef, offset: Int64(offset), data: chunk)
                offset = end
            }
            try await client.flushFork(forkRef)
            try? await client.closeFork(forkRef)
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    private func restoreInfo(of entry: MacZipEntry, in parentID: UInt32, name: String) async throws {
        try await client.setFileDirParams(
            volumeID: volumeID,
            directoryID: parentID,
            path: name,
            finderInfo: entry.finderInfo?.forNewItem,
            creationDate: entry.creationDate,
            modificationDate: entry.modificationDate
        )
    }

    private func namesInUse(in directoryID: UInt32) async throws -> Set<String> {
        if let known = usedNames[directoryID] { return known }
        let items = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
        return Set(items.map { $0.name.lowercased() })
    }

    /// The ID of a folder that is already on the server.
    ///
    /// A server may answer with the whole volume when it is asked for the volume's name in the top folder. That isn't a
    /// folder of this name.
    private static func folder(
        named name: String, in parentID: UInt32, volumeID: UInt16, client: AFPClient
    ) async -> UInt32? {
        guard let info = try? await client.getFileDirParams(volumeID: volumeID, directoryID: parentID, path: name),
              info.isDirectory, info.nodeID != parentID else { return nil }
        return info.nodeID
    }

    /// Finds the folder that an entry belongs in, and makes it and those around it when needed.
    private func ensureRemoteDir(_ components: [String]) async throws -> UInt32 {
        if let existing = dirIDMap[components] { return existing }
        let parentComps = Array(components.dropLast())
        let parentID = try await ensureRemoteDir(parentComps)
        let rawSeg = components.last ?? "Folder"
        var used = try await namesInUse(in: parentID)
        var cleanName = MacRomanCodec.sanitizeFilename(rawSeg, forHFSPlus: false)
        let isFromThisArchive = dirRecordMap.values.contains {
            $0.parentID == parentID && $0.name.lowercased() == cleanName.lowercased()
        }
        let resolvedID: UInt32
        // A folder that was there before the upload is filled; one made for another entry is not.
        if !isFromThisArchive,
           let existing = await Self.folder(named: cleanName, in: parentID, volumeID: volumeID, client: client) {
            resolvedID = existing
        } else {
            cleanName = ClassicMacAFPUnpackUploader.uniqueRemoteName(base: rawSeg, usedLowercased: &used)
            resolvedID = try await client.createDirectory(volumeID: volumeID, directoryID: parentID, name: cleanName)
        }
        usedNames[parentID] = used
        dirIDMap[components] = resolvedID
        dirRecordMap[components] = (parentID: parentID, name: cleanName)
        return resolvedID
    }
}

private extension MacZipEntry {
    var hasFinderInfoOrDates: Bool {
        finderInfo != nil || creationDate != nil || modificationDate != nil
    }
}

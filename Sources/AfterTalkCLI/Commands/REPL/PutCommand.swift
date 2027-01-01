// PutCommand.swift
// AfterTalkCLI
//
// Upload file command

import ArgumentParser
import Foundation
import AFPProtocol
import AfterTalkClient
import ClassicMacArchives
import Shared
import Utilities

struct Put: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "put", abstract: "Upload file")
    @Flag(name: .long, help: "Unpack a lossless macOS .zip (__MACOSX AppleDouble) archive onto the AFP volume")
    var unzip: Bool = false
    @Argument(help: "Local file path") var localPath: String
    @Argument(help: "Remote name") var remotePath: String?

    func run() async throws {
        let state = REPLCommands.state
        let url = MacCommandHelpers.expandURL(localPath)

        // Validate file exists
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CLIError.fileNotFound(localPath)
        }

        // Without a remote path, the local name: on disk ":" stands for "/", as in a typed path.
        let target = remotePath.map { AFPPath($0) }
        if unzip {
            try await state.inParent(of: target ?? AFPPath("")) { root in
                try await uploadMacZip(state: state, localURL: url, remoteRootName: root.filename)
            }
            return
        }
        try await state.inParent(of: target ?? AFPPath(url.lastPathComponent)) { name in
            try await uploadFile(state: state, url: url, targetName: name.filename)
        }
    }

    /// Upload one file into the current directory as `targetName`.
    private func uploadFile(state: CLIState, url: URL, targetName: String) async throws {
        // Read data fork
        let data = try Data(contentsOf: url)

        // Read resource fork (macOS named fork or Linux AppleDouble sidecar)
        let resourceFork = MetadataPreserver.readResourceFork(at: url.path) ?? Data()

        // Get FinderInfo from xattr or infer from extension
        var finderInfo = MetadataPreserver.getFinderInfo(at: url.path)

        if finderInfo == nil {
            // Infer type/creator from extension, or use TEXT/ttxt as default
            var info = FinderInfo()
            let ext = url.pathExtension
            if !ext.isEmpty {
                info.fileType = FourCharCode.fromExtension(ext)
            } else {
                info.fileType = FourCharCode.text  // Default to TEXT for unknown files
            }
            info.creator = FourCharCode.simpleText
            finderInfo = info
        }

        // Check if we should show progress (interactive mode + large file)
        let totalSize = Int64(data.count + resourceFork.count)
        let isInteractive = REPLHelpers.isInteractiveMode()
        let showProgress = isInteractive && totalSize >= TerminalProgress.progressBarThreshold

        if showProgress {
            try await state.uploadFileWithProgress(
                url.path,
                remoteName: targetName,
                data: data,
                resourceFork: resourceFork,
                finderInfo: finderInfo
            ) { current, total, isResourceFork in
                TerminalProgress.showUploadProgress(
                    name: targetName,
                    current: current,
                    total: total,
                    isResourceFork: isResourceFork
                )
            }
        } else {
            if isInteractive {
                TerminalProgress.showUploadStart(name: targetName)
            } else {
                print("Uploading: \(localPath)")
            }
            try await state.uploadFile(
                url.path,
                remoteName: targetName,
                data: data,
                resourceFork: resourceFork,
                finderInfo: finderInfo
            )
        }

        // Show completion
        let typeCreator = finderInfo.map { "\($0.fileType.stringValue)/\($0.creator.stringValue)" }
        if isInteractive {
            TerminalProgress.showUploadComplete(
                name: targetName,
                typeCreator: typeCreator,
                dataSize: Int64(data.count),
                rsrcSize: Int64(resourceFork.count)
            )
        } else {
            let rsrcInfo = resourceFork.isEmpty ? "" : " +\(REPLHelpers.formatSize(Int64(resourceFork.count))) rsrc"
            if let tc = typeCreator {
                printLine("Uploaded: \(targetName) (\(tc)) [\(REPLHelpers.formatSize(Int64(data.count)))\(rsrcInfo)]")
            } else {
                printLine("Uploaded: \(targetName) [\(REPLHelpers.formatSize(Int64(data.count)))\(rsrcInfo)]")
            }
        }
    }

    /// Unpack a lossless macOS `.zip` (`__MACOSX` AppleDouble) archive directly onto the AFP volume,
    /// restoring data forks, resource forks, 32-byte FinderInfo, folder structure, and timestamps.
    private func uploadMacZip(state: CLIState, localURL: URL, remoteRootName: String) async throws {
        let rawData = try Data(contentsOf: localURL)
        let archive = try MacZipArchive.parse(rawData)
        guard !archive.entries.isEmpty else {
            print("ZIP archive '\(localURL.lastPathComponent)' is empty.")
            return
        }

        let client = await state.afpClient
        guard let volumeID = await state.currentVolumeID else {
            throw ValidationError("No AFP volume is currently open.")
        }
        let startDirID = await state.currentDirectoryID

        // If the user provided an explicit remote folder name, create/use it as the unpack target.
        let baseDirID: UInt32
        let rootName = remoteRootName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rootName.isEmpty {
            let existing = try? await client.getFileDirParams(volumeID: volumeID, directoryID: startDirID, path: rootName)
            if let existing, existing.isDirectory {
                baseDirID = existing.nodeID
            } else {
                baseDirID = try await client.createDirectory(volumeID: volumeID, directoryID: startDirID, name: rootName)
            }
        } else {
            baseDirID = startDirID
        }

        var dirIDMap: [[String]: UInt32] = [[]: baseDirID]
        var dirRecordMap: [[String]: (parentID: UInt32, name: String)] = [:]
        var dirMetaToRestore: [(components: [String], finderInfo: FinderInfo?, creationDate: Date?, modificationDate: Date?)] = []

        // Different names can become the same once they are cut to 31 characters, so each folder keeps
        // track of its names. What is in the folder already counts too.
        var usedNames: [UInt32: Set<String>] = [:]

        func namesInUse(in directoryID: UInt32) async throws -> Set<String> {
            if let known = usedNames[directoryID] { return known }
            let items = try await client.enumerate(volumeID: volumeID, directoryID: directoryID)
            return Set(items.map { $0.name.lowercased() })
        }

        func ensureRemoteDir(_ components: [String]) async throws -> UInt32 {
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
            if !isFromThisArchive, let info = try? await client.getFileDirParams(volumeID: volumeID, directoryID: parentID, path: cleanName),
               info.isDirectory {
                resolvedID = info.nodeID
            } else {
                cleanName = ClassicMacAFPUnpackUploader.uniqueRemoteName(base: rawSeg, usedLowercased: &used)
                resolvedID = try await client.createDirectory(volumeID: volumeID, directoryID: parentID, name: cleanName)
            }
            usedNames[parentID] = used
            dirIDMap[components] = resolvedID
            dirRecordMap[components] = (parentID: parentID, name: cleanName)
            return resolvedID
        }

        let chunkSize = max(1, await client.maximumWriteSize)
        var uploadedFiles = 0
        var uploadedDirs = 0
        var totalDataBytes: Int64 = 0
        var totalRsrcBytes: Int64 = 0

        for entry in archive.entries {
            if entry.isDirectory {
                _ = try await ensureRemoteDir(entry.pathComponents)
                uploadedDirs += 1
                if entry.finderInfo != nil || entry.creationDate != nil || entry.modificationDate != nil {
                    dirMetaToRestore.append((
                        components: entry.pathComponents,
                        finderInfo: entry.finderInfo,
                        creationDate: entry.creationDate,
                        modificationDate: entry.modificationDate
                    ))
                }
            } else {
                let parentID = try await ensureRemoteDir(Array(entry.pathComponents.dropLast()))
                var used = try await namesInUse(in: parentID)
                let remoteFileName = ClassicMacAFPUnpackUploader.uniqueRemoteName(base: entry.name, usedLowercased: &used)
                usedNames[parentID] = used
                try await client.createFile(volumeID: volumeID, directoryID: parentID, name: remoteFileName)

                do {
                    for (isRes, forkData) in [(false, entry.dataFork), (true, entry.resourceFork)] where !forkData.isEmpty {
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

                    if entry.finderInfo != nil || entry.creationDate != nil || entry.modificationDate != nil {
                        try await client.setFileDirParams(
                            volumeID: volumeID,
                            directoryID: parentID,
                            path: remoteFileName,
                            finderInfo: entry.finderInfo?.forNewItem,
                            creationDate: entry.creationDate,
                            modificationDate: entry.modificationDate
                        )
                    }
                } catch {
                    // Half a file must not pass for the whole one.
                    await Task { try? await client.delete(volumeID: volumeID, directoryID: parentID, path: remoteFileName) }.value
                    throw error
                }

                uploadedFiles += 1
                totalDataBytes += Int64(entry.dataFork.count)
                totalRsrcBytes += Int64(entry.resourceFork.count)
            }
        }

        // Restore directory FinderInfo and dates deepest-first after child writes complete.
        for dirMeta in dirMetaToRestore.sorted(by: { $0.components.count > $1.components.count }) {
            guard let record = dirRecordMap[dirMeta.components] else { continue }
            try await client.setFileDirParams(
                volumeID: volumeID,
                directoryID: record.parentID,
                path: record.name,
                finderInfo: dirMeta.finderInfo?.forNewItem,
                creationDate: dirMeta.creationDate,
                modificationDate: dirMeta.modificationDate
            )
        }

        let rsrcInfo = totalRsrcBytes > 0 ? " +\(REPLHelpers.formatSize(totalRsrcBytes)) rsrc" : ""
        let adNote = archive.hasMacOSXMetadata ? " [__MACOSX AppleDouble restored]" : ""
        print("Unpacked Mac .zip: \(localURL.lastPathComponent) (\(uploadedFiles) file\(uploadedFiles == 1 ? "" : "s"), \(uploadedDirs) folder\(uploadedDirs == 1 ? "" : "s"), \(REPLHelpers.formatSize(totalDataBytes))\(rsrcInfo))\(adNote)")
    }
}

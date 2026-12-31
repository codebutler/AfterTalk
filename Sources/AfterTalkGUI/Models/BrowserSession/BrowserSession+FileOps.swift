// BrowserSession+FileOps.swift
// AfterTalkGUI
//
// Basic file operations, drag-and-drop moves, duplicate, and server-side copy/paste.

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import Utilities

extension BrowserSession {
    // MARK: - Basic File Operations

    func createFolder(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !isOperationRunning, !refuseIfReadOnly() else { return }
        isOperationRunning = true
        operationError = ""
        let targetDirID = currentDirectoryID
        Task { @MainActor in
            do {
                _ = try await client.createDirectory(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    name: trimmed
                )
                shouldCloseActiveModal = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
            isOperationRunning = false
        }
    }

    func deleteItems(_ targetItems: [AFPFileInfo]) {
        guard !targetItems.isEmpty, !isOperationRunning, !refuseIfReadOnly() else { return }
        isOperationRunning = true
        operationError = ""
        let pairs: [(item: AFPFileInfo, parentDirID: UInt32)] = operationItems(targetItems).map {
            ($0, $0.parentDirectoryID)
        }
        Task { @MainActor in
            do {
                for pair in pairs {
                    try await Self.deleteRecursive(
                        client: client,
                        volumeID: volumeID,
                        parentDirID: pair.parentDirID,
                        item: pair.item,
                        depth: 0
                    )
                    selectedNodeIDs.remove(pair.item.nodeID)
                }
                shouldCloseActiveModal = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
            }
            isOperationRunning = false
        }
    }

    nonisolated private static func deleteRecursive(
        client: AFPClient,
        volumeID: UInt16,
        parentDirID: UInt32,
        item: AFPFileInfo,
        depth: Int
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        if item.isDirectory {
            let children = try await client.enumerate(volumeID: volumeID, directoryID: item.nodeID)
            for child in children {
                try await deleteRecursive(
                    client: client,
                    volumeID: volumeID,
                    parentDirID: item.nodeID,
                    item: child,
                    depth: depth + 1
                )
            }
        }
        try await client.delete(volumeID: volumeID, directoryID: parentDirID, path: item.name)
    }

    func renameItem(_ item: AFPFileInfo, to newName: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != item.name, !isOperationRunning, !refuseIfReadOnly() else {
            completion?(false)
            return
        }
        isOperationRunning = true
        operationError = ""
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            var succeeded = false
            do {
                try await client.rename(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    oldPath: item.name,
                    newName: trimmed
                )
                shouldCloseActiveModal = true
                succeeded = true
                try await loadDirectory()
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
            }
            isOperationRunning = false
            completion?(succeeded)
        }
    }

    // MARK: - Move Items (Drag into folder / Cross-window drag)

    /// Move items into `destDirID` on this volume.
    /// - Parameter itemsToMove: result of `operationItems(_:)`, so each item names its own folder.
    func moveItems(
        _ itemsToMove: [AFPFileInfo],
        to destDirID: UInt32,
        sourceSession: BrowserSession? = nil
    ) {
        let filtered = itemsToMove.filter { $0.nodeID != destDirID && $0.parentDirectoryID != destDirID }
        guard !filtered.isEmpty, !refuseIfReadOnly(), sourceSession?.refuseIfReadOnly() != true else { return }

        Task { @MainActor [weak self, weak sourceSession] in
            guard let self else { return }
            do {
                for item in filtered {
                    try await self.client.moveAndRename(
                        volumeID: self.volumeID,
                        sourceDirectoryID: item.parentDirectoryID,
                        destDirectoryID: destDirID,
                        sourcePath: item.name,
                        destPath: "",
                        newName: item.name
                    )
                }
                self.refresh()
                if let src = sourceSession, src !== self {
                    src.refresh()
                }
            } catch {
                self.onError?(error.localizedDescription)
            }
        }
    }

    // MARK: - Duplicate & Server-Side Copy / Paste

    /// Clipboard holding `targetItems`, each with its own source folder.
    func makeClipboard(for targetItems: [AFPFileInfo]) -> FileClipboard {
        FileClipboard(client: client, volumeID: volumeID, items: operationItems(targetItems))
    }

    /// Duplicate each item next to its original.
    func duplicateItems(_ targetItems: [AFPFileInfo]) {
        copyItems(makeClipboard(for: targetItems), to: nil)
    }

    func pasteItems(from clipboard: FileClipboard) {
        copyItems(clipboard, to: currentDirectoryID)
    }

    /// Server-side copy into `destDirID`, or next to each original when it is `nil` (Duplicate).
    private func copyItems(_ clipboard: FileClipboard, to destDirID: UInt32?) {
        guard !clipboard.items.isEmpty, !isTransferring, !refuseIfReadOnly() else { return }

        isTransferring = true
        operationError = ""
        transferStatusLabel = destDirID == nil ? "Duplicating..." : "Copying..."
        transferFileName = clipboard.items.first?.name ?? ""
        transferProgress = 0
        transferBytesDone = 0
        let totalBytes = ForkLengths.total(of: clipboard.items)
        transferBytesTotal = totalBytes
        transferRateBytesPerSec = 0

        let srcClient = clipboard.client
        let srcVolID = clipboard.volumeID
        let dstClient = self.client
        let dstVolID = self.volumeID
        let itemsToCopy = clipboard.items
        let startTime = Date()

        let onProgress: @Sendable (String, Int64, Int64) -> Void = { [weak self] name, done, total in
            let elapsed = max(0.05, Date().timeIntervalSince(startTime))
            let rate = Double(done) / elapsed
            let frac = total > 0 ? min(1.0, Float(done) / Float(total)) : 0
            Task { @MainActor in
                self?.transferFileName = name
                self?.transferBytesDone = done
                self?.transferBytesTotal = total
                self?.transferRateBytesPerSec = rate
                self?.transferProgress = frac
            }
        }

        transferTask = Task.detached(priority: .userInitiated) { [weak self] in
            var completedBytes: Int64 = 0
            do {
                let longNames = await dstClient.afpVersion >= .afp30
                let sameVolume = ObjectIdentifier(srcClient) == ObjectIdentifier(dstClient) && srcVolID == dstVolID
                if sameVolume, let destDirID, itemsToCopy.contains(where: \.isDirectory) {
                    let enclosing = try await Self.enclosingFolders(
                        of: destDirID, client: dstClient, volumeID: dstVolID
                    )
                    if let folder = itemsToCopy.first(where: { $0.isDirectory && enclosing.contains($0.nodeID) }) {
                        throw BrowserTransferError.copyIntoItself(folder.name)
                    }
                }

                var usedNames: [UInt32: Set<String>] = [:]
                for item in itemsToCopy {
                    try Task.checkCancellation()
                    let targetDirID = destDirID ?? item.parentDirectoryID
                    if usedNames[targetDirID] == nil {
                        let existing = try await dstClient.enumerate(volumeID: dstVolID, directoryID: targetDirID)
                        usedNames[targetDirID] = Set(existing.map { $0.name.lowercased() })
                    }
                    var used = usedNames[targetDirID] ?? []
                    let destName = used.contains(item.name.lowercased())
                        ? RemoteNaming.copyName(base: item.name, used: &used, longNames: longNames)
                        : RemoteNaming.transferName(base: item.name, used: &used, longNames: longNames)
                    usedNames[targetDirID] = used

                    try await Self.copyItemRemote(
                        srcClient: srcClient, srcVolID: srcVolID, srcDirID: item.parentDirectoryID,
                        dstClient: dstClient, dstVolID: dstVolID, dstDirID: targetDirID,
                        item: item, destName: destName, longNames: longNames, depth: 0,
                        completedBytes: &completedBytes, totalBytes: totalBytes,
                        onProgress: onProgress
                    )
                }
                await MainActor.run { [weak self] in
                    self?.refresh()
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    self?.refresh()
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.operationError = error.localizedDescription
                    self?.onError?(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                self?.isTransferring = false
                self?.transferTask = nil
            }
        }
    }

    /// `directoryID` and every folder above it, up to the volume root (directory ID 2, *Inside
    /// AppleTalk, 2nd Ed.*, Ch. 13, "Directory IDs").
    nonisolated private static func enclosingFolders(
        of directoryID: UInt32, client: AFPClient, volumeID: UInt16
    ) async throws -> Set<UInt32> {
        var folders: Set<UInt32> = []
        var current = directoryID
        while current > 2, folders.insert(current).inserted {
            current = try await client.getFileDirParams(
                volumeID: volumeID, directoryID: current, path: ""
            ).parentDirectoryID
        }
        folders.insert(current)
        return folders
    }

    nonisolated private static func copyItemRemote(
        srcClient: AFPClient, srcVolID: UInt16, srcDirID: UInt32,
        dstClient: AFPClient, dstVolID: UInt16, dstDirID: UInt32,
        item: AFPFileInfo, destName: String, longNames: Bool, depth: Int,
        completedBytes: inout Int64, totalBytes: Int64,
        onProgress: @Sendable (String, Int64, Int64) -> Void
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()

        if item.isDirectory {
            // List before creating: the new folder must never be part of what is copied.
            let children = try await srcClient.enumerate(volumeID: srcVolID, directoryID: item.nodeID)
            let newDirID = try await dstClient.createDirectory(
                volumeID: dstVolID,
                directoryID: dstDirID,
                name: destName
            )
            var used: Set<String> = []
            for child in children {
                try await copyItemRemote(
                    srcClient: srcClient, srcVolID: srcVolID, srcDirID: item.nodeID,
                    dstClient: dstClient, dstVolID: dstVolID, dstDirID: newDirID,
                    item: child,
                    destName: RemoteNaming.transferName(base: child.name, used: &used, longNames: longNames),
                    longNames: longNames, depth: depth + 1,
                    completedBytes: &completedBytes, totalBytes: totalBytes,
                    onProgress: onProgress
                )
            }
            return
        }

        guard item.dataForkLength >= 0, item.dataForkLength <= Int64(Int32.max),
              item.resourceForkLength >= 0, item.resourceForkLength <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(max(item.dataForkLength, item.resourceForkLength))
        }

        try await dstClient.createFile(volumeID: dstVolID, directoryID: dstDirID, name: destName)

        do {
            let writeChunkSize = Int32(clamping: max(1, await dstClient.maximumWriteSize))
            for (isRes, listedLength) in [(false, item.dataForkLength), (true, item.resourceForkLength)] where listedLength > 0 {
                let dstFork = try await dstClient.openFork(
                    volumeID: dstVolID, directoryID: dstDirID, path: destName,
                    resourceFork: isRes, accessMode: .write
                )
                do {
                    try await readFork(
                        client: srcClient, volumeID: srcVolID, directoryID: srcDirID,
                        item: item, resourceFork: isRes, chunkSize: writeChunkSize
                    ) { offset, chunk in
                        _ = try await dstClient.write(forkRefNum: dstFork, offset: offset, data: chunk)
                        completedBytes += Int64(chunk.count)
                        onProgress(destName, completedBytes, totalBytes)
                    }
                    try await dstClient.flushFork(dstFork)
                    try? await dstClient.closeFork(dstFork)
                } catch {
                    try? await dstClient.closeFork(dstFork)
                    throw error
                }
            }
        } catch {
            await removePartialFile(client: dstClient, volumeID: dstVolID, directoryID: dstDirID, name: destName)
            throw error
        }

        if let fi = item.finderInfo {
            try? await dstClient.setFileDirParams(
                volumeID: dstVolID, directoryID: dstDirID, path: destName, finderInfo: fi
            )
        }
    }

}

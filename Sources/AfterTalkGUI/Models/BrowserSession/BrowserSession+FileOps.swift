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
        guard !name.isEmpty, !isOperationRunning, !refuseIfReadOnly() else { return }
        isOperationRunning = true
        operationError = ""
        let dialog = dialogNumber
        let targetDirID = currentDirectoryID
        Task { @MainActor in
            do {
                _ = try await client.createDirectory(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    name: name
                )
                finishChange(inDialog: dialog)
                try await loadDirectory()
            } catch {
                changeFailed(error, inDialog: dialog)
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
        let dialog = dialogNumber
        deleteTask = Task { @MainActor in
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
                    if dialog == dialogNumber { dialogItems.removeAll { $0.nodeID == pair.item.nodeID } }
                }
                finishChange(inDialog: dialog)
                try await loadDirectory()
            } catch {
                // The user may have cancelled. The items before that, or before an error, are gone.
                if !Task.isCancelled { changeFailed(error, inDialog: dialog) }
                // In a task of its own, because this one may be cancelled.
                if isOpen { await Task { try? await loadDirectory() }.value }
            }
            isOperationRunning = false
            deleteTask = nil
        }
    }

    /// Cancel in the Delete dialog: nothing more is deleted.
    func cancelDelete() {
        deleteTask?.cancel()
        beginDialog()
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
        try Task.checkCancellation()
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
        try Task.checkCancellation()
        try await client.delete(volumeID: volumeID, directoryID: parentDirID, path: item.name)
    }

    /// The name is used as typed: Mac OS allows spaces at the start and end, and often sorts by them.
    /// - Parameter dialog: ``dialogNumber`` if the Rename dialog asks.
    func renameItem(
        _ item: AFPFileInfo, to newName: String, inDialog dialog: Int? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !newName.isEmpty, newName != item.name, !refuseIfReadOnly() else {
            completion?(false)
            return
        }
        guard !isOperationRunning else {
            let message = "\"\(item.name)\" was not renamed, because another change to this volume is still running. Try again when it has finished."
            onError?(message)
            completion?(false)
            return
        }
        isOperationRunning = true
        operationError = ""
        let targetDirID = directoryID(for: item)
        afterEarlierItemChanges { [self] in
            var succeeded = false
            do {
                try await client.rename(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    oldPath: item.name,
                    newName: newName
                )
                finishChange(inDialog: dialog)
                succeeded = true
                try await loadDirectory()
            } catch {
                changeFailed(error, inDialog: dialog)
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
            // Also after an error, because some items may have been moved.
            defer {
                self.refresh()
                if let sourceSession, sourceSession !== self { sourceSession.refresh() }
            }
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
        guard !clipboard.items.isEmpty, !refuseIfReadOnly(), !refuseIfTransferring() else { return }

        let totalBytes = ForkLengths.total(of: clipboard.items)

        let srcClient = clipboard.client
        let srcVolID = clipboard.volumeID
        let dstClient = self.client
        let dstVolID = self.volumeID
        let itemsToCopy = clipboard.items
        transferSource = (client: srcClient, volumeID: srcVolID)

        startTransfer(destDirID == nil ? "Duplicating..." : "Copying...", fileName: clipboard.items.first?.name ?? "", totalBytes: totalBytes, refreshWhenCancelled: true) { [weak self] onProgress in
            var completedBytes: Int64 = 0
            var unsaved: [String] = []
            let longNames = await dstClient.afpVersion >= .afp30
            let sameVolume = ObjectIdentifier(srcClient) == ObjectIdentifier(dstClient) && srcVolID == dstVolID
            if let destDirID, itemsToCopy.contains(where: \.isDirectory) {
                // Two logins to one server have the same folders.
                var isSameFolder = sameVolume
                if !isSameFolder {
                    isSameFolder = await Self.isSameFolder(
                        destDirID, on: srcClient, volumeID: srcVolID, as: dstClient, volumeID: dstVolID
                    )
                }
                let enclosing: Set<UInt32> = isSameFolder
                    ? try await Self.enclosingFolders(of: destDirID, client: dstClient, volumeID: dstVolID) : []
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
                    completedBytes: &completedBytes, unsaved: &unsaved, totalBytes: totalBytes,
                    onProgress: onProgress
                )
            }
            Task { @MainActor [weak self] in
                self?.refresh()
            }
            if let first = unsaved.first {
                throw BrowserTransferError.finderInfoNotCopied(first, others: unsaved.count - 1)
            }
        }
    }

    /// Whether two logins show the same folder under `directoryID`. AFP has no number for a volume that holds for
    /// every login, so the server's name and what it says about the folder are compared.
    nonisolated private static func isSameFolder(
        _ directoryID: UInt32, on client: AFPClient, volumeID: UInt16, as other: AFPClient, volumeID otherVolumeID: UInt16
    ) async -> Bool {
        guard await client.serverName == other.serverName,
              let folder = try? await client.getFileDirParams(volumeID: volumeID, directoryID: directoryID, path: ""),
              let same = try? await other.getFileDirParams(volumeID: otherVolumeID, directoryID: directoryID, path: "")
        else { return false }
        return folder.name == same.name && folder.parentDirectoryID == same.parentDirectoryID
            && folder.creationDate == same.creationDate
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
        completedBytes: inout Int64, unsaved: inout [String], totalBytes: Int64,
        onProgress: @Sendable (String, Int64, Int64) -> Void
    ) async throws {
        guard depth < maxRecursionDepth else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try Task.checkCancellation()

        if item.isDirectory {
            // Finder may have changed the folder's icon, window or dates since
            // the browser listed it. Read them by ID before creating the copy.
            let folder = try await srcClient.getFileDirParams(
                volumeID: srcVolID, directoryID: item.nodeID, path: ""
            )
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
                    completedBytes: &completedBytes, unsaved: &unsaved, totalBytes: totalBytes,
                    onProgress: onProgress
                )
            }
            // Last, because each new item changes the folder's modification date.
            await copyFinderInfo(of: folder, to: destName, client: dstClient, volumeID: dstVolID, directoryID: dstDirID, unsaved: &unsaved)
            return
        }

        // The folder may have been listed while another Mac was still saving this file.
        let item = try await srcClient.getFileDirParams(volumeID: srcVolID, directoryID: srcDirID, path: item.name)

        guard item.dataForkLength >= 0, item.dataForkLength <= Int64(Int32.max),
              item.resourceForkLength >= 0, item.resourceForkLength <= Int64(Int32.max) else {
            throw BrowserTransferError.fileTooLarge(max(item.dataForkLength, item.resourceForkLength))
        }

        try await createFile(client: dstClient, volumeID: dstVolID, directoryID: dstDirID, name: destName)

        do {
            let writeChunkSize = Int32(clamping: max(1, await dstClient.maximumWriteSize))
            for (isRes, listedLength) in [(false, item.dataForkLength), (true, item.resourceForkLength)] where listedLength > 0 {
                let dstFork = try await openFork(
                    client: dstClient, volumeID: dstVolID, directoryID: dstDirID, path: destName,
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

        await copyFinderInfo(of: item, to: destName, client: dstClient, volumeID: dstVolID, directoryID: dstDirID, unsaved: &unsaved)
    }

    /// Gives a copy the type, creator, icon position, label and dates of the original. Adds its name to
    /// `unsaved` when the server refuses them.
    nonisolated private static func copyFinderInfo(
        of item: AFPFileInfo, to name: String, client: AFPClient, volumeID: UInt16, directoryID: UInt32,
        unsaved: inout [String]
    ) async {
        guard item.finderInfo != nil || item.creationDate != nil || item.modificationDate != nil else { return }
        do {
            try await client.setFileDirParams(
                volumeID: volumeID, directoryID: directoryID, path: name, finderInfo: item.finderInfo,
                creationDate: item.creationDate, modificationDate: item.modificationDate
            )
        } catch {
            unsaved.append(name)
        }
    }

}

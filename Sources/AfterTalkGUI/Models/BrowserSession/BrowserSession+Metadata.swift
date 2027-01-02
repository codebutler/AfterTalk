// BrowserSession+Metadata.swift
// AfterTalkGUI
//
// File type detection and Get Info metadata editing (Type/Creator, Label, Locked, Invisible).

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import ClassicMacFormats

extension BrowserSession {
    // MARK: - File Type Detection & Metadata Editing (Get Info)

    func detectFileType(_ item: AFPFileInfo) async -> (type: String, creator: String)? {
        guard let data = await readFileHead(item, length: 1024) else { return nil }
        guard !data.isEmpty else { return nil }

        if data.count >= 4 {
            let first4 = String(data: data.prefix(4), encoding: .ascii) ?? ""
            if first4.hasPrefix("%PDF") { return (type: "PDF ", creator: "CARO") }
            if first4.hasPrefix("GIF8") { return (type: "GIFf", creator: "ogle") }
            if data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 { return (type: "PNGf", creator: "ogle") }
            if first4.hasPrefix("SITD") || first4.hasPrefix("SIT!") { return (type: "SITD", creator: "SIT!") }
        }
        if data.count >= 8, let first8 = String(data: data.prefix(8), encoding: .ascii), first8.hasPrefix("StuffIt ") {
            return (type: "SIT5", creator: "SIT!")
        }
        // Disk Copy 4.2 header: byte 82..83 == 0x01 0x00 (private magic) and Pascal volume name <= 63 chars
        if data.count >= 84, data[0] > 0, data[0] <= 63, data[82] == 0x01, data[83] == 0x00 {
            return (type: "dImg", creator: "dCpy")
        }
        if data.count >= 2, data[0] == 0xFF, data[1] == 0xD8 { return (type: "JPEG", creator: "ogle") }
        if data.count >= 2, data[0] == 0x42, data[1] == 0x4D { return (type: "BMPf", creator: "ogle") }
        if let str = String(data: data.prefix(10), encoding: .ascii), str.hasPrefix("(This file") {
            return (type: "TEXT", creator: "ttxt")
        }

        let printableCount = data.prefix(256).filter { byte in
            (byte >= 0x20 && byte <= 0x7E) || byte == 0x0A || byte == 0x0D || byte == 0x09
        }.count
        let sampleSize = min(data.count, 256)
        if sampleSize > 0 && printableCount == sampleSize {
            return (type: "TEXT", creator: "ttxt")
        }

        // Extension fallback for raw disk images / archives with no magic header in the first 1 KB
        switch (item.name as NSString).pathExtension.lowercased() {
        case "img", "dsk", "smi":
            return (type: "dImg", creator: "ddsk")
        case "sit":
            return (type: "SITD", creator: "SIT!")
        default:
            return nil
        }
    }

    /// - Parameters:
    ///   - item: Asked for when the change is carried out, because an earlier one can have renamed the item.
    ///   - type, creator: `nil` keeps the code as it is.
    func setTypeCreator(
        _ item: @autoclosure @escaping @MainActor () -> AFPFileInfo, type: String?, creator: String?,
        completion: (@MainActor (AFPFileInfo?) -> Void)? = nil
    ) {
        changeItem(item, completion: completion) { [self] item, folder in
            try await changeFinderInfo(of: item, in: folder) { info in
                if let type { info.fileType = ClassicMacFormats.FourCharCode(type) }
                if let creator { info.creator = ClassicMacFormats.FourCharCode(creator) }
            }
        }
    }

    func setLabelColor(
        _ item: @autoclosure @escaping @MainActor () -> AFPFileInfo, colorIndex: Int,
        completion: (@MainActor (AFPFileInfo?) -> Void)? = nil
    ) {
        changeItem(item, completion: completion) { [self] item, folder in
            try await changeFinderInfo(of: item, in: folder) { $0.finderFlags.setLabelColor(colorIndex) }
        }
    }

    func setLocked(
        _ item: @autoclosure @escaping @MainActor () -> AFPFileInfo, locked: Bool,
        completion: (@MainActor (AFPFileInfo?) -> Void)? = nil
    ) {
        guard !item().isDirectory else { completion?(nil); return }
        changeItem(item, completion: completion) { [self] item, folder in
            let lockBits: AFPFileInfo.FileAttributes = [.writeInhibit, .renameInhibit, .deleteInhibit]
            try await client.setAttributes(
                volumeID: volumeID, directoryID: folder, path: item.name, isDirectory: false,
                attributes: lockBits, set: locked
            )
        }
    }

    func setInvisible(
        _ item: @autoclosure @escaping @MainActor () -> AFPFileInfo, invisible: Bool,
        completion: (@MainActor (AFPFileInfo?) -> Void)? = nil
    ) {
        changeItem(item, completion: completion) { [self] item, folder in
            try await client.setAttributes(
                volumeID: volumeID, directoryID: folder, path: item.name, isDirectory: item.isDirectory,
                attributes: .invisible, set: invisible
            )
            try? await changeFinderInfo(of: item, in: folder) { info in
                if invisible {
                    info.finderFlags.insert(.isInvisible)
                } else {
                    info.finderFlags.remove(.isInvisible)
                }
            }
        }
    }

    /// Changes one item, lists the folder again and gives `completion` what the server has now, or `nil`
    /// after an error.
    private func changeItem(
        _ item: @escaping @MainActor () -> AFPFileInfo,
        completion: (@MainActor (AFPFileInfo?) -> Void)?,
        change: @escaping @MainActor (_ item: AFPFileInfo, _ folder: UInt32) async throws -> Void
    ) {
        guard !refuseIfReadOnly() else { completion?(nil); return }
        let folder = directoryID(for: item())
        afterEarlierItemChanges { [self] in
            let item = item()
            do {
                try await change(item, folder)
                try await loadDirectory()
                completion?(try? await client.getFileDirParams(volumeID: volumeID, directoryID: folder, path: item.name))
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    /// Runs `change` once the changes before it are done, so that two quick ones in Get Info can't undo each
    /// other, and the second one finds the item under its new name.
    func afterEarlierItemChanges(_ change: @escaping @MainActor () async -> Void) {
        let earlier = lastItemChange
        lastItemChange = Task { @MainActor in
            await earlier?.value
            await change()
        }
    }

    /// Changes a part of the Finder info. AFP sets all 32 bytes at once (*Inside AppleTalk, 2nd Ed.*, Ch. 13,
    /// `FPSetFileDirParms`), so the rest is read from the server just before.
    func changeFinderInfo(
        of item: AFPFileInfo, in folder: UInt32, _ change: (inout FinderInfo) -> Void
    ) async throws {
        let current = try await client.getFileDirParams(volumeID: volumeID, directoryID: folder, path: item.name)
        var info = current.finderInfo ?? FinderInfo(isDirectory: item.isDirectory)
        change(&info)
        try await client.setFileDirParams(volumeID: volumeID, directoryID: folder, path: item.name, finderInfo: info)
    }
}

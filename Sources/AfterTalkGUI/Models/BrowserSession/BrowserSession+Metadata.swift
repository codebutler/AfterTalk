// BrowserSession+Metadata.swift
// AfterTalkGUI
//
// File type detection and Get Info metadata editing (Type/Creator, Label, Locked, Invisible).

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import Utilities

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

    /// - Parameters type, creator: `nil` keeps the code as it is.
    func setTypeCreator(_ item: AFPFileInfo, type: String?, creator: String?, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        guard !refuseIfReadOnly() else { completion?(nil); return }
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                var fi = item.finderInfo ?? FinderInfo(isDirectory: item.isDirectory)
                if let type { fi.fileType = Utilities.FourCharCode(type) }
                if let creator { fi.creator = Utilities.FourCharCode(creator) }
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    finderInfo: fi
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    func setLabelColor(_ item: AFPFileInfo, colorIndex: Int, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        guard !refuseIfReadOnly() else { completion?(nil); return }
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                var fi = item.finderInfo ?? FinderInfo(isDirectory: item.isDirectory)
                fi.finderFlags.setLabelColor(colorIndex)
                try await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    finderInfo: fi
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    func setLocked(_ item: AFPFileInfo, locked: Bool, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        guard !refuseIfReadOnly() else { completion?(nil); return }
        guard !item.isDirectory else { completion?(nil); return }
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                let lockBits: AFPFileInfo.FileAttributes = [.writeInhibit, .renameInhibit, .deleteInhibit]
                try await client.setAttributes(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    isDirectory: false,
                    attributes: lockBits,
                    set: locked
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }

    func setInvisible(_ item: AFPFileInfo, invisible: Bool, completion: (@MainActor (AFPFileInfo?) -> Void)? = nil) {
        guard !refuseIfReadOnly() else { completion?(nil); return }
        let targetDirID = directoryID(for: item)
        Task { @MainActor in
            do {
                try await client.setAttributes(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    isDirectory: item.isDirectory,
                    attributes: .invisible,
                    set: invisible
                )
                var fi = item.finderInfo ?? FinderInfo(isDirectory: item.isDirectory)
                if invisible {
                    fi.finderFlags.insert(.isInvisible)
                } else {
                    fi.finderFlags.remove(.isInvisible)
                }
                try? await client.setFileDirParams(
                    volumeID: volumeID,
                    directoryID: targetDirID,
                    path: item.name,
                    finderInfo: fi
                )
                try await loadDirectory()
                let refreshed = try? await client.getFileDirParams(volumeID: volumeID, directoryID: targetDirID, path: item.name)
                completion?(refreshed)
            } catch {
                operationError = error.localizedDescription
                onError?(error.localizedDescription)
                completion?(nil)
            }
        }
    }
}

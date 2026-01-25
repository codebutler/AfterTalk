// AFPItem.swift
// ClassicShareFS
//
// FSKit item (file/directory) representation for AFP volumes

import Foundation
import FSKit
import AFPProtocol
import Utilities

/// FSKit item representation for AFP files and directories
final class AFPItem: FSItem {
    let nodeID: UInt32
    let volumeID: UInt16
    let parentDirectoryID: UInt32

    let name: String
    let isDirectory: Bool

    // Metadata
    var fileAttributes: AFPFileInfo.FileAttributes
    var creationDate: Date?
    var modificationDate: Date?
    var backupDate: Date?

    // Fork sizes (32-bit for AFP 2.x)
    var dataForkLength: Int64
    var resourceForkLength: Int64

    // Finder info
    var finderInfo: FinderInfo?

    // Directory-specific
    var offspringCount: UInt16

    // For tracking open files - we track open mode per item
    var openModes: FSVolume.OpenModes = []

    init(info: AFPFileInfo, volumeID: UInt16) {
        self.volumeID = volumeID
        self.nodeID = info.nodeID
        self.parentDirectoryID = info.parentDirectoryID
        self.name = info.name
        self.isDirectory = info.isDirectory
        self.fileAttributes = info.attributes
        self.creationDate = info.creationDate
        self.modificationDate = info.modificationDate
        self.backupDate = info.backupDate
        self.dataForkLength = info.dataForkLength
        self.resourceForkLength = info.resourceForkLength
        self.finderInfo = info.finderInfo
        self.offspringCount = info.offspringCount

        super.init()
    }

    /// Create root directory item
    static func rootItem(volumeID: UInt16) -> AFPItem {
        let rootInfo = AFPFileInfo(
            nodeID: 2,  // AFP root directory is always ID 2
            parentDirectoryID: 1,
            isDirectory: true,
            name: ""
        )
        return AFPItem(info: rootInfo, volumeID: volumeID)
    }

    /// Update item with fresh info from server
    func update(from info: AFPFileInfo) {
        fileAttributes = info.attributes
        creationDate = info.creationDate
        modificationDate = info.modificationDate
        backupDate = info.backupDate
        dataForkLength = info.dataForkLength
        resourceForkLength = info.resourceForkLength
        finderInfo = info.finderInfo
        offspringCount = info.offspringCount
    }

    // MARK: - FSItem.Identifier

    /// FSKit item identifier (used when packing directory entries)
    var itemIdentifier: FSItem.Identifier {
        return FSItem.Identifier(rawValue: UInt64(nodeID)) ?? .rootDirectory
    }

    // MARK: - FSItem.Attributes

    /// Build FSItem.Attributes for this item
    func buildAttributes() -> FSItem.Attributes {
        let attrs = FSItem.Attributes()

        // Type
        if isDirectory {
            attrs.type = .directory
            attrs.mode = 0o755  // rwxr-xr-x
        } else {
            attrs.type = .file
            attrs.mode = 0o644  // rw-r--r--
        }

        // Size
        attrs.size = UInt64(max(0, dataForkLength))
        attrs.allocSize = UInt64((max(0, dataForkLength) + 4095) / 4096 * 4096)  // Round up to 4K

        // Times (convert Date to timespec)
        if let created = creationDate {
            attrs.birthTime = created.timespec
        }
        if let modified = modificationDate {
            attrs.modifyTime = modified.timespec
            attrs.changeTime = modified.timespec
            attrs.accessTime = modified.timespec
        }
        if let backup = backupDate {
            attrs.backupTime = backup.timespec
        }

        // Owner/Group (Classic Mac OS doesn't have Unix permissions)
        attrs.uid = 501  // Typical first user on macOS
        attrs.gid = 20   // staff

        // Links
        attrs.linkCount = 1

        // BSD flags (none set for AFP items)
        attrs.flags = 0

        // Node ID
        attrs.fileID = FSItem.Identifier(rawValue: UInt64(nodeID)) ?? .rootDirectory
        attrs.parentID = FSItem.Identifier(rawValue: UInt64(parentDirectoryID)) ?? .parentOfRoot

        return attrs
    }

    /// FSItem type for directory packing
    var itemType: FSItem.ItemType {
        return isDirectory ? .directory : .file
    }

    /// File type code from Finder Info
    var fileTypeCode: Utilities.FourCharCode? {
        return finderInfo?.fileType
    }

    /// Creator code from Finder Info
    var creatorCode: Utilities.FourCharCode? {
        return finderInfo?.creator
    }

    /// Whether this item is invisible (Finder flag)
    var isInvisible: Bool {
        return fileAttributes.contains(.invisible) ||
               (finderInfo?.finderFlags.contains(.isInvisible) ?? false)
    }

    /// Whether this item is an alias
    var isAlias: Bool {
        return finderInfo?.finderFlags.contains(.isAlias) ?? false
    }

    /// Whether this item is locked
    var isLocked: Bool {
        return fileAttributes.contains(.writeInhibit) ||
               fileAttributes.contains(.deleteInhibit)
    }
}

// MARK: - Hashable & Equatable

extension AFPItem {
    static func == (lhs: AFPItem, rhs: AFPItem) -> Bool {
        return lhs.volumeID == rhs.volumeID && lhs.nodeID == rhs.nodeID
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(volumeID)
        hasher.combine(nodeID)
        return hasher.finalize()
    }
}

// MARK: - CustomStringConvertible

extension AFPItem {
    override var description: String {
        let type = isDirectory ? "dir" : "file"
        return "AFPItem(\(type), nodeID=\(nodeID), '\(name)')"
    }
}

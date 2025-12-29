// AFPItem.swift
// RetroMountFS
//
// FSKit item (file/directory) representation for AFP volumes

import Foundation
import FSKit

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

        // Set FSItem properties
        self.itemID = FSItemID(value: UInt64(nodeID))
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

    // MARK: - FSItem Properties

    var attributes: FSItemAttributes {
        let attrs = FSItemAttributes()

        // Type
        if isDirectory {
            attrs.type = .directory
            attrs.mode = FSItemAttributes.Mode(rawValue: 0o755)  // rwxr-xr-x
        } else {
            attrs.type = .regular
            attrs.mode = FSItemAttributes.Mode(rawValue: 0o644)  // rw-r--r--
        }

        // Size
        attrs.size = UInt64(dataForkLength)
        attrs.allocatedSize = UInt64((dataForkLength + 4095) / 4096 * 4096)  // Round up to 4K

        // Times
        if let created = creationDate {
            attrs.birthTime = created
        }
        if let modified = modificationDate {
            attrs.modifyTime = modified
            attrs.changeTime = modified
        }

        // Owner/Group (Classic Mac OS doesn't have Unix permissions)
        attrs.uid = 501  // Typical first user on macOS
        attrs.gid = 20   // staff

        // Links
        attrs.numLinks = 1

        // Node ID
        attrs.fileID = UInt64(nodeID)

        return attrs
    }

    /// File type code from Finder Info
    var fileTypeCode: FourCharCode? {
        return finderInfo?.fileType
    }

    /// Creator code from Finder Info
    var creatorCode: FourCharCode? {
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

extension AFPItem: CustomStringConvertible {
    var description: String {
        let type = isDirectory ? "dir" : "file"
        return "AFPItem(\(type), nodeID=\(nodeID), '\(name)')"
    }
}

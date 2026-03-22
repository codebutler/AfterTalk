// AFPItem.swift
// AfterTalkFS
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

    // Synthetic AppleDouble support
    /// Whether this is a synthetic AppleDouble item (._filename)
    var isSyntheticAppleDouble: Bool = false

    /// For synthetic items: the base file's node ID
    var baseFileNodeID: UInt32?

    // Synthetic .DS_Store support
    /// Whether this is a synthetic .DS_Store item (stored only in memory)
    var isSyntheticDSStore: Bool = false

    /// Timestamp of last metadata refresh from server
    /// Used to avoid excessive network calls for xattr reads
    var lastRefreshed: Date = Date()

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
    /// Uses a fixed timestamp (AFP epoch: 2000-01-01) for stability.
    /// Changing timestamps cause Finder to invalidate its caches, so we use
    /// a stable value that won't change between activate() calls.
    static func rootItem(volumeID: UInt16, volumeName: String = "AFP Volume") -> AFPItem {
        let rootInfo = AFPFileInfo(
            nodeID: 2,  // AFP root directory is always ID 2
            parentDirectoryID: 1,
            isDirectory: true,
            name: volumeName
        )
        let item = AFPItem(info: rootInfo, volumeID: volumeID)
        // Use AFP epoch (2000-01-01 00:00:00 UTC) for stable timestamps
        // This prevents Finder cache invalidation from timestamp changes
        let afpEpoch = Date(timeIntervalSince1970: 946_684_800)
        item.creationDate = afpEpoch
        item.modificationDate = afpEpoch
        return item
    }

    /// Create a synthetic AppleDouble item from a base file
    /// - Parameters:
    ///   - baseItem: The base file that this AppleDouble represents
    ///   - appleDoubleSize: The calculated size of the AppleDouble data
    /// - Returns: A synthetic AFPItem representing the ._filename
    static func syntheticAppleDouble(from baseItem: AFPItem, appleDoubleSize: Int) -> AFPItem {
        // Use high bit to mark synthetic node IDs (won't collide with AFP's 31-bit node IDs)
        let syntheticNodeID = baseItem.nodeID | 0x80000000
        let info = AFPFileInfo(
            nodeID: syntheticNodeID,
            parentDirectoryID: baseItem.parentDirectoryID,
            isDirectory: false,
            name: "._" + baseItem.name
        )
        let item = AFPItem(info: info, volumeID: baseItem.volumeID)
        item.isSyntheticAppleDouble = true
        item.baseFileNodeID = baseItem.nodeID
        item.dataForkLength = Int64(appleDoubleSize)
        item.creationDate = baseItem.creationDate
        item.modificationDate = baseItem.modificationDate
        item.finderInfo = nil  // Synthetic items don't have their own FinderInfo
        return item
    }

    /// Create a synthetic .DS_Store item for a directory
    /// - Parameters:
    ///   - parentNodeID: The node ID of the parent directory
    ///   - volumeID: The volume ID
    ///   - size: The size of the cached .DS_Store data
    /// - Returns: A synthetic AFPItem representing the .DS_Store file
    /// Uses bit 30 (0x40000000) to mark synthetic .DS_Store node IDs
    static func syntheticDSStore(parentNodeID: UInt32, volumeID: UInt16, size: Int) -> AFPItem {
        // Use bit 30 for synthetic .DS_Store (bit 31 is used for AppleDouble)
        let syntheticNodeID = parentNodeID | 0x40000000
        let info = AFPFileInfo(
            nodeID: syntheticNodeID,
            parentDirectoryID: parentNodeID,
            isDirectory: false,
            name: ".DS_Store"
        )
        let item = AFPItem(info: info, volumeID: volumeID)
        item.isSyntheticDSStore = true
        item.dataForkLength = Int64(size)
        // Use current time for .DS_Store timestamps
        let now = Date()
        item.creationDate = now
        item.modificationDate = now
        item.finderInfo = nil  // .DS_Store files don't have FinderInfo
        return item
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
        lastRefreshed = Date()
    }

    // MARK: - FSItem.Identifier

    /// FSKit item identifier (used when packing directory entries)
    var itemIdentifier: FSItem.Identifier {
        if nodeID == 2 {
            return .rootDirectory
        }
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

        // BSD flags — set UF_HIDDEN for invisible items so macOS Finder hides them
        attrs.flags = isInvisible ? UInt32(UF_HIDDEN) : 0

        // Node ID - use proper FSKit identifiers for root directory
        if nodeID == 2 {
            // AFP root directory (nodeID=2) maps to FSKit's root directory
            attrs.fileID = .rootDirectory
            attrs.parentID = .parentOfRoot
        } else {
            attrs.fileID = FSItem.Identifier(rawValue: UInt64(nodeID)) ?? .rootDirectory
            attrs.parentID = FSItem.Identifier(rawValue: UInt64(parentDirectoryID)) ?? .parentOfRoot
        }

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

    /// Formatted type/creator string for logging (e.g., "TEXT/ttxt" or "none")
    var typeCreatorString: String {
        return finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
    }

    /// Whether this item is invisible (Finder flag or system folder)
    var isInvisible: Bool {
        return fileAttributes.contains(.invisible) ||
               (finderInfo?.finderFlags.contains(.isInvisible) ?? false) ||
               isSystemFolder
    }

    /// Whether this is a system folder hidden by the Finder (not by invisible flag)
    var isSystemFolder: Bool {
        guard isDirectory, parentDirectoryID == 2 else { return false }
        switch name {
        case "Desktop Folder", "Trash", "Temporary Items",
             "TheFindByContentFolder", "TheVolumeSettingsFolder",
             "Network Trash Folder":
            return true
        default:
            return false
        }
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

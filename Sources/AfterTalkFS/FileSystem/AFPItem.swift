// AFPItem.swift
// AfterTalkFS
//
// Thread-safe FSKit item (file/directory) representation for AFP volumes

import Foundation
import FSKit
import SystemConfiguration
import AFPProtocol
import Utilities

/// Thread-safe FSKit item representation for AFP files and directories
final class AFPItem: FSItem, @unchecked Sendable {
    private let lock = NSLock()

    let nodeID: UInt32
    let volumeID: UInt16
    let isDirectory: Bool

    // Synthetic flags (immutable after init/factory setup)
    let isSyntheticAppleDouble: Bool
    let baseFileNodeID: UInt32?
    let isSyntheticDSStore: Bool

    // Mutable state protected by `lock`
    private var _parentDirectoryID: UInt32
    private var _name: String
    private var _fileAttributes: AFPFileInfo.FileAttributes
    private var _creationDate: Date?
    private var _modificationDate: Date?
    private var _backupDate: Date?
    private var _dateToRestore: Date?
    private var _dataForkLength: Int64
    private var _resourceForkLength: Int64
    private var _finderInfo: FinderInfo?
    private var _offspringCount: UInt16
    private var _openModes: FSVolume.OpenModes = []
    private var _lastRefreshed: Date = Date()

    var parentDirectoryID: UInt32 {
        get { withLock { _parentDirectoryID } }
    }

    var name: String {
        get { withLock { _name } }
    }

    var fileAttributes: AFPFileInfo.FileAttributes {
        get { withLock { _fileAttributes } }
        set { withLock { _fileAttributes = newValue } }
    }

    var creationDate: Date? {
        get { withLock { _creationDate } }
        set { withLock { _creationDate = newValue } }
    }

    var modificationDate: Date? {
        get { withLock { _modificationDate } }
        set { withLock { _modificationDate = newValue } }
    }

    var backupDate: Date? {
        get { withLock { _backupDate } }
        set { withLock { _backupDate = newValue } }
    }

    var dataForkLength: Int64 {
        get { withLock { _dataForkLength } }
        set { withLock { _dataForkLength = newValue } }
    }

    var resourceForkLength: Int64 {
        get { withLock { _resourceForkLength } }
        set { withLock { _resourceForkLength = newValue } }
    }

    /// The modification date to set again once the file is closed.
    var dateToRestore: Date? {
        get { withLock { _dateToRestore } }
        set { withLock { _dateToRestore = newValue } }
    }

    var finderInfo: FinderInfo? {
        get { withLock { _finderInfo } }
        set { withLock { _finderInfo = newValue } }
    }

    var offspringCount: UInt16 {
        get { withLock { _offspringCount } }
        set { withLock { _offspringCount = newValue } }
    }

    var openModes: FSVolume.OpenModes {
        get { withLock { _openModes } }
        set { withLock { _openModes = newValue } }
    }

    var lastRefreshed: Date {
        get { withLock { _lastRefreshed } }
        set { withLock { _lastRefreshed = newValue } }
    }

    /// True if `finderInfo` exists and contains at least one non-zero byte
    var hasNonZeroFinderInfo: Bool {
        withLock {
            guard let fi = _finderInfo else { return false }
            return fi.data.contains { $0 != 0 }
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    init(
        info: AFPFileInfo,
        volumeID: UInt16,
        isSyntheticAppleDouble: Bool = false,
        baseFileNodeID: UInt32? = nil,
        isSyntheticDSStore: Bool = false
    ) {
        self.volumeID = volumeID
        self.nodeID = info.nodeID
        self.isDirectory = info.isDirectory
        self.isSyntheticAppleDouble = isSyntheticAppleDouble
        self.baseFileNodeID = baseFileNodeID
        self.isSyntheticDSStore = isSyntheticDSStore

        self._parentDirectoryID = info.parentDirectoryID
        self._name = info.name
        self._fileAttributes = info.attributes
        self._creationDate = info.creationDate
        self._modificationDate = info.modificationDate
        self._backupDate = info.backupDate
        self._dataForkLength = info.dataForkLength
        self._resourceForkLength = info.resourceForkLength
        self._finderInfo = info.finderInfo
        self._offspringCount = info.offspringCount

        super.init()
    }

    static func rootItem(volumeID: UInt16, volumeName: String = "AFP Volume") -> AFPItem {
        let rootInfo = AFPFileInfo(
            nodeID: 2,
            parentDirectoryID: 1,
            isDirectory: true,
            name: volumeName
        )
        let item = AFPItem(info: rootInfo, volumeID: volumeID)
        let afpEpoch = Date(timeIntervalSince1970: 946_684_800)
        item.creationDate = afpEpoch
        item.modificationDate = afpEpoch
        // The first look at it asks the server for the real dates and the Finder info.
        item.lastRefreshed = .distantPast
        return item
    }

    static func syntheticAppleDouble(from baseItem: AFPItem, appleDoubleSize: Int) -> AFPItem {
        let syntheticNodeID = baseItem.nodeID | 0x80000000
        let info = AFPFileInfo(
            nodeID: syntheticNodeID,
            parentDirectoryID: baseItem.parentDirectoryID,
            isDirectory: false,
            name: "._" + baseItem.name
        )
        let item = AFPItem(
            info: info,
            volumeID: baseItem.volumeID,
            isSyntheticAppleDouble: true,
            baseFileNodeID: baseItem.nodeID
        )
        item.dataForkLength = Int64(appleDoubleSize)
        item.creationDate = baseItem.creationDate
        item.modificationDate = baseItem.modificationDate
        item.finderInfo = nil
        return item
    }

    static func syntheticDSStore(parentNodeID: UInt32, volumeID: UInt16, size: Int) -> AFPItem {
        let syntheticNodeID = parentNodeID | 0x40000000
        let info = AFPFileInfo(
            nodeID: syntheticNodeID,
            parentDirectoryID: parentNodeID,
            isDirectory: false,
            name: ".DS_Store"
        )
        let item = AFPItem(
            info: info,
            volumeID: volumeID,
            isSyntheticDSStore: true
        )
        item.dataForkLength = Int64(size)
        let now = Date()
        item.creationDate = now
        item.modificationDate = now
        item.finderInfo = nil
        return item
    }

    /// Take over what the server says. With `keepingLength`, writes in progress know the length better.
    func update(from info: AFPFileInfo, keepingLength: Bool = false) {
        withLock {
            _fileAttributes = info.attributes
            _creationDate = info.creationDate
            _modificationDate = info.modificationDate
            _backupDate = info.backupDate
            if !keepingLength { _dataForkLength = info.dataForkLength }
            _resourceForkLength = info.resourceForkLength
            _finderInfo = info.finderInfo
            _offspringCount = info.offspringCount
            _lastRefreshed = Date()
        }
    }

    func rename(to newName: String, parentDirectoryID newParentID: UInt32) {
        withLock {
            _name = newName
            _parentDirectoryID = newParentID
            _modificationDate = Date()
        }
    }

    /// Where the server lists the item now. Nothing was changed, so the modification date stays.
    func place(name: String, parentDirectoryID: UInt32) {
        withLock {
            _name = name
            _parentDirectoryID = parentDirectoryID
        }
    }

    /// Data was written up to `end`. Several writes can finish at once and in any order.
    func grow(to end: Int64) {
        withLock {
            _dataForkLength = max(_dataForkLength, end)
            _modificationDate = Date()
            _dateToRestore = nil
        }
    }

    func updateSizeAndModTime(newLength: Int64) {
        withLock {
            _dataForkLength = newLength
            _modificationDate = Date()
            _dateToRestore = nil
        }
    }

    // MARK: - FSItem.Identifier

    var itemIdentifier: FSItem.Identifier {
        if nodeID == 2 {
            return .rootDirectory
        }
        return FSItem.Identifier(rawValue: UInt64(nodeID)) ?? .rootDirectory
    }

    /// The account that owns everything on the volume, because AFP 2.x has no accounts that macOS knows: the one the
    /// extension runs as, or, should macOS run it as root, the one logged in at the screen.
    private static let owner: (uid: uid_t, gid: gid_t) = {
        guard getuid() == 0 else { return (getuid(), getgid()) }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) != nil, uid != 0 else { return (501, 20) }
        return (uid, gid)
    }()

    // MARK: - FSItem.Attributes

    func buildAttributes() -> FSItem.Attributes {
        withLock {
            let attrs = FSItem.Attributes()

            if isDirectory {
                attrs.type = .directory
                attrs.mode = 0o755
            } else {
                attrs.type = .file
                attrs.mode = 0o644
            }

            let safeLen = max(0, _dataForkLength)
            attrs.size = UInt64(safeLen)
            attrs.allocSize = (UInt64(safeLen) + 4095) / 4096 * 4096

            if let created = _creationDate {
                attrs.birthTime = created.timespec
            }
            if let modified = _modificationDate {
                attrs.modifyTime = modified.timespec
                attrs.changeTime = modified.timespec
                attrs.accessTime = modified.timespec
            }
            if let backup = _backupDate {
                attrs.backupTime = backup.timespec
            }

            attrs.uid = Self.owner.uid
            attrs.gid = Self.owner.gid
            attrs.linkCount = 1

            let invisible = _fileAttributes.contains(.invisible) ||
                (_finderInfo?.finderFlags.contains(.isInvisible) ?? false) ||
                isSystemFolderLocked()
            attrs.flags = invisible ? UInt32(UF_HIDDEN) : 0

            if nodeID == 2 {
                attrs.fileID = .rootDirectory
                attrs.parentID = .parentOfRoot
            } else {
                attrs.fileID = FSItem.Identifier(rawValue: UInt64(nodeID)) ?? .rootDirectory
                attrs.parentID = FSItem.Identifier(rawValue: UInt64(_parentDirectoryID)) ?? .parentOfRoot
            }

            return attrs
        }
    }

    private func isSystemFolderLocked() -> Bool {
        guard isDirectory, _parentDirectoryID == 2 else { return false }
        switch _name {
        case "Desktop Folder", "Trash", "Temporary Items",
             "TheFindByContentFolder", "TheVolumeSettingsFolder",
             "Network Trash Folder":
            return true
        default:
            return false
        }
    }

    var itemType: FSItem.ItemType {
        isDirectory ? .directory : .file
    }

    var fileTypeCode: Utilities.FourCharCode? {
        finderInfo?.fileType
    }

    var creatorCode: Utilities.FourCharCode? {
        finderInfo?.creator
    }

    var typeCreatorString: String {
        finderInfo.map { "\($0.fileType)/\($0.creator)" } ?? "none"
    }

    var isInvisible: Bool {
        withLock {
            _fileAttributes.contains(.invisible) ||
            (_finderInfo?.finderFlags.contains(.isInvisible) ?? false) ||
            isSystemFolderLocked()
        }
    }

    var isAlias: Bool {
        finderInfo?.finderFlags.contains(.isAlias) ?? false
    }

    var isLocked: Bool {
        withLock {
            _fileAttributes.contains(.writeInhibit) ||
            _fileAttributes.contains(.deleteInhibit)
        }
    }

    // MARK: - NSObject Equality & Hashing

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? AFPItem else { return false }
        return self.volumeID == other.volumeID && self.nodeID == other.nodeID
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(volumeID)
        hasher.combine(nodeID)
        return hasher.finalize()
    }

    override var description: String {
        let type = isDirectory ? "dir" : "file"
        return "AFPItem(\(type), nodeID=\(nodeID), '\(name)')"
    }
}

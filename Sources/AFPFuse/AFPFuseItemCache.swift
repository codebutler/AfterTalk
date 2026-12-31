// AFPFuseItemCache.swift
// AFPFuse
//
// Bounded in-memory cache mapping FUSE node IDs (root = 1) <-> AFP node IDs (root = 2)
// and parent-directory + name lookups for mounted Classic Mac AFP volumes.

public import Foundation
public import AFPProtocol
public import Utilities

/// Cached metadata for an AFP file or directory exposed via FUSE.
public struct AFPFuseItem: Sendable {
    public let afpNodeID: UInt32
    public var parentDirectoryID: UInt32
    public var name: String
    public let isDirectory: Bool
    public var dataForkLength: Int64
    public var resourceForkLength: Int64
    public var creationDate: Date?
    public var modificationDate: Date?
    public var finderInfo: FinderInfo?
    public var attributes: AFPFileInfo.FileAttributes
    public var offspringCount: UInt16

    public var fuseNodeID: UInt64 {
        afpNodeID == 2 ? FuseProtocolConstants.rootNodeID : UInt64(afpNodeID)
    }

    public init(from info: AFPFileInfo, parentDirectoryID: UInt32? = nil) {
        self.afpNodeID = info.nodeID
        self.parentDirectoryID = parentDirectoryID ?? info.parentDirectoryID
        self.name = info.name
        self.isDirectory = info.isDirectory
        self.dataForkLength = info.dataForkLength
        self.resourceForkLength = info.resourceForkLength
        self.creationDate = info.creationDate
        self.modificationDate = info.modificationDate
        self.finderInfo = info.finderInfo
        self.attributes = info.attributes
        self.offspringCount = info.offspringCount
    }

    public static func root(name: String, modificationDate: Date? = nil, creationDate: Date? = nil) -> AFPFuseItem {
        var info = AFPFileInfo(nodeID: 2, parentDirectoryID: 1, isDirectory: true, name: name)
        info.creationDate = creationDate ?? Date()
        info.modificationDate = modificationDate ?? Date()
        return AFPFuseItem(from: info, parentDirectoryID: 1)
    }
}

/// Bounded cache for FUSE <-> AFP node resolution.
///
/// The bound applies to items that the kernel does not know. The kernel may use a node ID that
/// it got in a reply at any time until it sends FORGET, so those items must stay.
public struct AFPFuseItemCache: Sendable {
    public static let defaultMaxEntries = 10_000
    private let maxEntries: Int

    private struct CacheKey: Hashable, Sendable {
        let parentAFPDirID: UInt32
        let lowercaseName: String

        init(parentAFPDirID: UInt32, name: String) {
            self.parentAFPDirID = parentAFPDirID
            self.lowercaseName = name.lowercased()
        }
    }

    private struct Entry: Sendable {
        var item: AFPFuseItem
        var cachedAt: Date
    }

    private var byFuseID: [UInt64: Entry] = [:]
    private var byParentAndName: [CacheKey: UInt64] = [:]
    /// How often each node ID was given to the kernel and not yet forgotten (`nlookup` in
    /// libfuse; `fuse_forget_in` in `include/uapi/linux/fuse.h`).
    private var kernelLookups: [UInt64: UInt64] = [:]

    public init(maxEntries: Int = Self.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    public static func afpDirectoryID(forFuseNodeID fuseNodeID: UInt64) -> UInt32 {
        fuseNodeID == FuseProtocolConstants.rootNodeID ? 2 : UInt32(truncatingIfNeeded: fuseNodeID)
    }

    public mutating func upsert(_ item: AFPFuseItem) {
        let fid = item.fuseNodeID
        if let existing = byFuseID[fid] {
            let oldKey = CacheKey(parentAFPDirID: existing.item.parentDirectoryID, name: existing.item.name)
            let newKey = CacheKey(parentAFPDirID: item.parentDirectoryID, name: item.name)
            if oldKey != newKey, byParentAndName[oldKey] == fid {
                byParentAndName.removeValue(forKey: oldKey)
            }
        } else if byFuseID.count >= maxEntries + kernelLookups.count {
            evictOldest()
        }

        byFuseID[fid] = Entry(item: item, cachedAt: Date())
        if fid != FuseProtocolConstants.rootNodeID {
            let key = CacheKey(parentAFPDirID: item.parentDirectoryID, name: item.name)
            byParentAndName[key] = fid
        }
    }

    /// Counts one more reference to `fuseNodeID` that a reply gives to the kernel.
    public mutating func addKernelLookup(_ fuseNodeID: UInt64) {
        guard fuseNodeID != FuseProtocolConstants.rootNodeID else { return }
        kernelLookups[fuseNodeID, default: 0] += 1
    }

    /// Drops `count` references, as the kernel asks in FORGET.
    public mutating func forgetKernelLookups(_ fuseNodeID: UInt64, count: UInt64) {
        guard let current = kernelLookups[fuseNodeID] else { return }
        kernelLookups[fuseNodeID] = current > count ? current - count : nil
    }

    public func get(fuseNodeID: UInt64) -> AFPFuseItem? {
        byFuseID[fuseNodeID]?.item
    }

    public func get(parentAFPDirID: UInt32, name: String) -> AFPFuseItem? {
        let key = CacheKey(parentAFPDirID: parentAFPDirID, name: name)
        guard let fid = byParentAndName[key] else { return nil }
        return byFuseID[fid]?.item
    }

    public mutating func remove(fuseNodeID: UInt64) {
        guard fuseNodeID != FuseProtocolConstants.rootNodeID else { return }
        if let existing = byFuseID.removeValue(forKey: fuseNodeID) {
            let key = CacheKey(parentAFPDirID: existing.item.parentDirectoryID, name: existing.item.name)
            if byParentAndName[key] == fuseNodeID {
                byParentAndName.removeValue(forKey: key)
            }
        }
    }

    public mutating func remove(parentAFPDirID: UInt32, name: String) {
        let key = CacheKey(parentAFPDirID: parentAFPDirID, name: name)
        if let fid = byParentAndName.removeValue(forKey: key) {
            byFuseID.removeValue(forKey: fid)
        }
    }

    public mutating func removeChildren(ofParentAFPDirID parentID: UInt32) {
        let keys = byParentAndName.keys.filter { $0.parentAFPDirID == parentID }
        for key in keys {
            if let fid = byParentAndName.removeValue(forKey: key) {
                byFuseID.removeValue(forKey: fid)
            }
        }
    }

    public mutating func clear() {
        let root = byFuseID[FuseProtocolConstants.rootNodeID]
        byFuseID.removeAll()
        byParentAndName.removeAll()
        if let root {
            byFuseID[FuseProtocolConstants.rootNodeID] = root
        }
    }

    public var count: Int { byFuseID.count }

    private mutating func evictOldest() {
        let evictCount = max(1, maxEntries / 10)
        let sorted = byFuseID
            .filter { $0.key != FuseProtocolConstants.rootNodeID && kernelLookups[$0.key] == nil }
            .sorted { $0.value.cachedAt < $1.value.cachedAt }
        for (fid, entry) in sorted.prefix(evictCount) {
            byFuseID.removeValue(forKey: fid)
            let key = CacheKey(parentAFPDirID: entry.item.parentDirectoryID, name: entry.item.name)
            if byParentAndName[key] == fid {
                byParentAndName.removeValue(forKey: key)
            }
        }
    }
}

// AFPTreeLimit.swift
// AFPProtocol
//
// The size at which walking through all folders of a server ends.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Counts what a walk through the folders of a server keeps in memory, and ends it when that is too much.
///
/// AFP has no limit for the number of folders on a volume (*Inside AppleTalk, 2nd Ed.*, Ch. 13, p. 13-14: directory
/// IDs are 32 bits wide), so a broken or hostile server can list new ones for ever. The
/// limit is far above what the disks of old Macs hold.
public struct AFPTreeLimit: Sendable {
    /// The most files and folders in one walk.
    public static let maximumItems = 500_000
    /// The most bytes of names and paths in one walk. Paths grow with the depth, so counting items is not enough.
    public static let maximumPathBytes = 128 << 20

    /// A walk reached the limit.
    public struct Exceeded: LocalizedError, Equatable {
        public init() {}

        public var errorDescription: String? {
            "The server lists more files and folders than can be read at once (the limit is "
                + "\(AFPTreeLimit.maximumItems) items). Choose a folder with fewer items."
        }
    }

    private var itemsLeft: Int
    private var pathBytesLeft: Int

    public init(items: Int = maximumItems, pathBytes: Int = maximumPathBytes) {
        itemsLeft = items
        pathBytesLeft = pathBytes
    }

    /// Counts the items of one folder. Call it as soon as the folder is listed, before its folders are entered:
    /// each level keeps its list until all folders below are done.
    public mutating func count(items: Int) throws {
        guard items <= itemsLeft else { throw Exceeded() }
        itemsLeft -= items
    }

    /// Counts the items in one reply of a folder's listing, with their names.
    mutating func count(listed items: [AFPFileInfo]) throws {
        try count(items: items.count)
        for item in items { try count(path: item.name) }
    }

    /// Counts a path that the walk keeps, also as a list of names.
    public mutating func count(path: String, names: Int = 0) throws {
        let bytes = path.utf8.count + names * MemoryLayout<String>.stride
        guard bytes <= pathBytesLeft else { throw Exceeded() }
        pathBytesLeft -= bytes
    }
}

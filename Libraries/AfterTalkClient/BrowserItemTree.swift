// BrowserItemTree.swift
// AfterTalkClient
//
// The browser's items, its expanded folders, and what is selected.
//
// This is the part of the file browser that has nothing to do with drawing:
// which item a row refers to, which directory that item actually lives in, and
// which items a selection names. It lives here rather than in the GUI target
// because the GUI is an executable that no test target can import, and every
// browser bug this project has had was in exactly this logic — a selection
// stored as row indices that shifted under it, rows inside an expanded folder
// that could not be selected, and a delete sent to the directory being browsed
// rather than the one the item was in.

public import AFPProtocol
import Foundation

/// Identifies an item independently of its position in the list.
///
/// The server's node ID is used when it supplied one; otherwise the parent
/// directory and name, which together name exactly one item.
public struct BrowserItemKey: Hashable, Sendable {
    public let parentDirectoryID: UInt32
    public let nodeID: UInt32
    public let name: String

    public init(_ item: AFPFileInfo) {
        self.parentDirectoryID = item.parentDirectoryID
        self.nodeID = item.nodeID
        self.name = item.name
    }
}

/// One row of the flattened list view.
public struct BrowserListEntry: Sendable {
    public let item: AFPFileInfo
    /// How deep inside expanded folders this row sits; 0 for a top-level item.
    public let depth: Int
    /// The directory the item is in, which AFP operations need.
    public let directoryID: UInt32

    public init(item: AFPFileInfo, depth: Int, directoryID: UInt32) {
        self.item = item
        self.depth = depth
        self.directoryID = directoryID
    }
}

/// The items on display, including the contents of any expanded folders.
public struct BrowserItemTree: Sendable {
    /// The directory being browsed.
    public var currentDirectoryID: UInt32
    /// Its contents.
    public var items: [AFPFileInfo]
    /// Contents of expanded folders, keyed by the folder's node ID.
    public var expandedContents: [UInt32: [AFPFileInfo]]
    /// Which folders are expanded, by node ID.
    public var expandedFolders: Set<UInt32>

    public init(
        currentDirectoryID: UInt32,
        items: [AFPFileInfo] = [],
        expandedContents: [UInt32: [AFPFileInfo]] = [:],
        expandedFolders: Set<UInt32> = []
    ) {
        self.currentDirectoryID = currentDirectoryID
        self.items = items
        self.expandedContents = expandedContents
        self.expandedFolders = expandedFolders
    }

    /// The rows the list view shows, in order, with expanded folders inline.
    public func flattenedEntries() -> [BrowserListEntry] {
        var entries: [BrowserListEntry] = []
        func append(_ list: [AFPFileInfo], depth: Int, parentID: UInt32) {
            for item in list {
                entries.append(
                    BrowserListEntry(item: item, depth: depth, directoryID: parentID))
                if item.isDirectory, expandedFolders.contains(item.nodeID),
                    let children = expandedContents[item.nodeID]
                {
                    append(children, depth: depth + 1, parentID: item.nodeID)
                }
            }
        }
        append(items, depth: 0, parentID: currentDirectoryID)
        return entries
    }

    /// The directory an item actually lives in.
    ///
    /// Answered from the tree the browser built, which knows where it fetched
    /// each list from, rather than from a field on the item: a destructive
    /// operation should not depend on what a server chose to fill in.
    public func parentDirectoryID(of item: AFPFileInfo) -> UInt32 {
        if let found = search(for: BrowserItemKey(item), in: items, parentID: currentDirectoryID) {
            return found
        }
        return item.parentDirectoryID != 0 ? item.parentDirectoryID : currentDirectoryID
    }

    private func search(
        for key: BrowserItemKey, in list: [AFPFileInfo], parentID: UInt32
    ) -> UInt32? {
        for item in list {
            if BrowserItemKey(item) == key { return parentID }
            if item.isDirectory, let children = expandedContents[item.nodeID],
                let found = search(for: key, in: children, parentID: item.nodeID)
            {
                return found
            }
        }
        return nil
    }

    /// The selected items, in list order, including rows inside expanded
    /// folders.
    public func selectedItems(matching keys: Set<BrowserItemKey>) -> [AFPFileInfo] {
        var result: [AFPFileInfo] = []
        var seen: Set<BrowserItemKey> = []
        func visit(_ list: [AFPFileInfo]) {
            for item in list {
                let key = BrowserItemKey(item)
                if keys.contains(key), seen.insert(key).inserted {
                    result.append(item)
                }
                if item.isDirectory, let children = expandedContents[item.nodeID] {
                    visit(children)
                }
            }
        }
        visit(items)
        return result
    }

    /// Keys for everything a given view shows.
    public func allKeys(includingExpanded: Bool) -> Set<BrowserItemKey> {
        if includingExpanded {
            return Set(flattenedEntries().map { BrowserItemKey($0.item) })
        }
        return Set(items.map { BrowserItemKey($0) })
    }
}

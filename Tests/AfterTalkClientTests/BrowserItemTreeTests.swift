// BrowserItemTreeTests.swift
// AfterTalkClientTests
//
// Every file-browser bug in this project has been in this logic, and until now
// none of it could be tested: it lived in an executable target. The cases below
// are the ones that actually went wrong — a selection that followed row indices
// as they shifted, rows inside an expanded folder that could not be selected at
// all, and a delete addressed to the directory being browsed rather than the
// one the item was in.

import AFPProtocol
import Foundation
import Testing

@testable import AfterTalkClient

@Suite struct BrowserItemTreeTests {

    private func file(
        _ name: String, id: UInt32, parent: UInt32, isDirectory: Bool = false
    ) -> AFPFileInfo {
        var info = AFPFileInfo()
        info.name = name
        info.nodeID = id
        info.parentDirectoryID = parent
        info.isDirectory = isDirectory
        return info
    }

    /// Root (2) holds "Docs" (a folder) and "Loose.txt"; Docs holds "Inner.txt".
    private func treeWithExpandedFolder() -> BrowserItemTree {
        let docs = file("Docs", id: 10, parent: 2, isDirectory: true)
        let loose = file("Loose.txt", id: 11, parent: 2)
        let inner = file("Inner.txt", id: 12, parent: 10)
        return BrowserItemTree(
            currentDirectoryID: 2,
            items: [docs, loose],
            expandedContents: [10: [inner]],
            expandedFolders: [10]
        )
    }

    @Test("An expanded folder's children appear inline, indented")
    func flattenedIncludesChildren() {
        let entries = treeWithExpandedFolder().flattenedEntries()
        #expect(entries.map(\.item.name) == ["Docs", "Inner.txt", "Loose.txt"])
        #expect(entries.map(\.depth) == [0, 1, 0])
    }

    @Test("Each row carries the directory its item is in")
    func entriesCarryTheirDirectory() {
        let entries = treeWithExpandedFolder().flattenedEntries()
        #expect(entries[0].directoryID == 2)
        #expect(entries[1].directoryID == 10, "the child is in Docs, not the root")
        #expect(entries[2].directoryID == 2)
    }

    @Test("A collapsed folder's children do not appear")
    func collapsedFolderHidesChildren() {
        var tree = treeWithExpandedFolder()
        tree.expandedFolders = []
        #expect(tree.flattenedEntries().map(\.item.name) == ["Docs", "Loose.txt"])
    }

    @Test("An item inside an expanded folder resolves to that folder")
    func parentOfNestedItem() {
        let tree = treeWithExpandedFolder()
        let inner = file("Inner.txt", id: 12, parent: 10)
        #expect(tree.parentDirectoryID(of: inner) == 10)
    }

    @Test("A top-level item resolves to the directory being browsed")
    func parentOfTopLevelItem() {
        let tree = treeWithExpandedFolder()
        #expect(tree.parentDirectoryID(of: file("Loose.txt", id: 11, parent: 2)) == 2)
    }

    @Test("The tree is believed over the item's own field")
    func treeWinsOverTheItemField() {
        // A server that fills in a wrong or stale parent must not be able to
        // redirect a delete: the tree knows where the list came from.
        let tree = treeWithExpandedFolder()
        var lying = file("Inner.txt", id: 12, parent: 10)
        #expect(tree.parentDirectoryID(of: lying) == 10)
        lying.name = "Inner.txt"
        #expect(tree.parentDirectoryID(of: lying) == 10)
    }

    @Test("An item the tree has never seen falls back to its own field")
    func unknownItemUsesItsField() {
        let tree = treeWithExpandedFolder()
        #expect(tree.parentDirectoryID(of: file("Elsewhere", id: 99, parent: 77)) == 77)
    }

    @Test("An unknown item with no parent field falls back to the current directory")
    func unknownItemWithNoParent() {
        let tree = treeWithExpandedFolder()
        #expect(tree.parentDirectoryID(of: file("Elsewhere", id: 99, parent: 0)) == 2)
    }

    @Test("A selection can include a row inside an expanded folder")
    func selectionReachesNestedRows() {
        let tree = treeWithExpandedFolder()
        let keys: Set<BrowserItemKey> = [BrowserItemKey(file("Inner.txt", id: 12, parent: 10))]
        #expect(tree.selectedItems(matching: keys).map(\.name) == ["Inner.txt"])
    }

    @Test("Selected items come back in list order, not selection order")
    func selectionIsInListOrder() {
        let tree = treeWithExpandedFolder()
        let keys: Set<BrowserItemKey> = [
            BrowserItemKey(file("Loose.txt", id: 11, parent: 2)),
            BrowserItemKey(file("Docs", id: 10, parent: 2, isDirectory: true)),
        ]
        #expect(tree.selectedItems(matching: keys).map(\.name) == ["Docs", "Loose.txt"])
    }

    @Test("Selection survives a reordering of the list")
    func selectionSurvivesSorting() {
        // The bug this covers: selection held as row indices silently came to
        // mean different files when the list was re-sorted.
        var tree = treeWithExpandedFolder()
        let keys: Set<BrowserItemKey> = [BrowserItemKey(file("Loose.txt", id: 11, parent: 2))]
        #expect(tree.selectedItems(matching: keys).map(\.name) == ["Loose.txt"])

        tree.items.reverse()
        #expect(tree.selectedItems(matching: keys).map(\.name) == ["Loose.txt"])
    }

    @Test("A key names one item even when two share a name")
    func sameNameDifferentDirectories() {
        let outer = file("Notes", id: 20, parent: 2)
        let inner = file("Notes", id: 21, parent: 10)
        let docs = file("Docs", id: 10, parent: 2, isDirectory: true)
        let tree = BrowserItemTree(
            currentDirectoryID: 2,
            items: [docs, outer],
            expandedContents: [10: [inner]],
            expandedFolders: [10]
        )
        let selected = tree.selectedItems(matching: [BrowserItemKey(inner)])
        #expect(selected.count == 1)
        #expect(selected[0].nodeID == 21)
        #expect(tree.parentDirectoryID(of: selected[0]) == 10)
    }

    @Test("Select-all covers expanded rows in list view but not in icon view")
    func selectAllScope() {
        let tree = treeWithExpandedFolder()
        #expect(tree.allKeys(includingExpanded: true).count == 3)
        #expect(tree.allKeys(includingExpanded: false).count == 2)
    }

    @Test("Nested expansion flattens to the right depths")
    func deeplyNested() {
        let outer = file("Outer", id: 30, parent: 2, isDirectory: true)
        let middle = file("Middle", id: 31, parent: 30, isDirectory: true)
        let leaf = file("Leaf.txt", id: 32, parent: 31)
        let tree = BrowserItemTree(
            currentDirectoryID: 2,
            items: [outer],
            expandedContents: [30: [middle], 31: [leaf]],
            expandedFolders: [30, 31]
        )
        let entries = tree.flattenedEntries()
        #expect(entries.map(\.item.name) == ["Outer", "Middle", "Leaf.txt"])
        #expect(entries.map(\.depth) == [0, 1, 2])
        #expect(entries.map(\.directoryID) == [2, 30, 31])
        #expect(tree.parentDirectoryID(of: leaf) == 31)
    }

    @Test("An expanded folder with no cached contents is just a row")
    func expandedButNotYetLoaded() {
        var tree = treeWithExpandedFolder()
        tree.expandedContents = [:]
        #expect(tree.flattenedEntries().map(\.item.name) == ["Docs", "Loose.txt"])
    }
}

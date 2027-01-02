// BrowserSafetyTests.swift
// AfterTalkGUITests

import Foundation
import Testing
import Utilities
import AFPProtocol
import ClassicMacArchives
@testable import AfterTalkGUI

@Suite("Finder window safety helpers")
struct BrowserSafetyTests {
    @Test("Same-named folders stay apart in a Mac .zip")
    func sameNamedFolders() throws {
        var taken: Set<String> = []
        var archive = Data()
        var writer = MacZipWriter { archive.append($0) }
        for (folder, file) in [("Assets", "A.txt"), ("assets", "B.txt")] {
            let path = LocalNaming.uniquePath(for: folder, in: [], taken: &taken)
            try writer.append(MacZipEntry(pathComponents: path, isDirectory: true))
            let inside = LocalNaming.uniquePath(for: file, in: path, taken: &taken)
            try writer.append(MacZipEntry(pathComponents: inside, isDirectory: false, dataFork: Data(file.utf8)))
        }
        try writer.finish()
        let files = try MacZipArchive.parse(archive).entries.filter { !$0.isDirectory }.map { $0.pathComponents }
        #expect(Set(files) == [["Assets", "A.txt"], ["assets 2", "B.txt"]])
    }

    @Test("A browser download keeps resource forks")
    func downloadFormat() {
        func file(fork: Int64) -> AFPFileInfo {
            var info = item(1, parent: 2)
            info.resourceForkLength = fork
            return info
        }
        let folder = item(3, parent: 2, folder: true)
        func format(_ items: [AFPFileInfo]) -> BrowserSession.DownloadFormat {
            BrowserSession.downloadFormat(for: items, inBrowser: true)
        }
        #expect(format([file(fork: 0)]) == .file)
        #expect(format([file(fork: 9)]) == .macBinary)
        #expect(format([folder]) == .macZip)
        #expect(format([file(fork: 9), file(fork: 0)]) == .macZip)
        #expect(BrowserSession.downloadFormat(for: [folder], inBrowser: false) == .folder)
        #expect(BrowserSession.downloadFormat(for: [file(fork: 9)], inBrowser: false) == .file)
    }

    private func item(_ id: UInt32, parent: UInt32, folder: Bool = false) -> AFPFileInfo {
        AFPFileInfo(nodeID: id, parentDirectoryID: parent, isDirectory: folder, name: "item \(id)")
    }

    @Test("Fork totals saturate instead of trapping on bad server lengths")
    func forkTotals() {
        #expect(ForkLengths.sum(3, 4) == 7)
        #expect(ForkLengths.sum(.max, 1) == .max)
        #expect(ForkLengths.sum(-5, 4) == 4)
        #expect(ForkLengths.initialCapacity(for: .max) == 1024 * 1024)
        #expect(ForkLengths.initialCapacity(for: -1) == 0)
    }

    @Test("A corrupt saved window rectangle does not overflow Int16")
    func windowGeometry() throws {
        let corrupt = try #require(StoredWindowGeometry.size(
            of: (top: .min, left: .min, bottom: .max, right: .max)
        ))
        #expect(corrupt.width == StoredWindowGeometry.maximumExtent)
        #expect(corrupt.height == StoredWindowGeometry.maximumExtent)
        #expect(StoredWindowGeometry.size(of: (top: 10, left: 10, bottom: 10, right: 50)) == nil)
    }

    @Test("Items inside a selected folder are left to that folder")
    func selectionScope() {
        let folder = item(20, parent: 2, folder: true)
        let nested = item(22, parent: 21)
        let other = item(30, parent: 2)
        let parents: [UInt32: UInt32] = [20: 2, 21: 20, 22: 21, 30: 2]
        let kept = SelectionScope.topLevel([folder, nested, other], parents: parents)
        #expect(kept.map(\.nodeID) == [20, 30])
    }

    @Test("A parent cycle reported by a server ends the search")
    func selectionScopeCycle() {
        let kept = SelectionScope.topLevel(
            [item(5, parent: 6), item(9, parent: 2, folder: true)], parents: [5: 6, 6: 7, 7: 6]
        )
        #expect(kept.map(\.nodeID) == [5, 9])
    }

    @Test("Remote names fit the 31 byte limit and never collide")
    func remoteNames() {
        let long = String(repeating: "a", count: 31)
        var used: Set<String> = [long]
        let first = RemoteNaming.copyName(base: long, used: &used)
        let second = RemoteNaming.copyName(base: long, used: &used)
        #expect(first != second)
        #expect(first.hasSuffix(" copy"))
        #expect(second.hasSuffix(" copy 2"))
        #expect(first.count <= 31 && second.count <= 31)

        var taken: Set<String> = ["readme"]
        #expect(RemoteNaming.unique(base: "ReadMe", used: &taken) == "ReadMe 2")
        #expect(RemoteNaming.transferName(base: "Notes", used: &taken, longNames: true) == "Notes")
    }

    @Test("Local names keep the extension and skip taken names")
    func localNames() throws {
        #expect(LocalNaming.uniqueName(for: "a.txt") { ["a.txt", "a 2.txt"].contains($0) } == "a 3.txt")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A broken link must count as taken, or a write would go through it.
        try FileManager.default.createSymbolicLink(
            atPath: folder.appendingPathComponent("link").path, withDestinationPath: "/nonexistent/target"
        )
        #expect(LocalNaming.uniqueName(for: "link", in: folder) == "link 2")
        #expect(LocalNaming.uniqueName(for: "free", in: folder) == "free")

        // A companion copied before its main file leaves the main file's name free.
        try Data().write(to: folder.appendingPathComponent("._App"))
        #expect(LocalNaming.uniqueName(for: "App", in: folder) == "App")
    }

    @Test("A file and its companion are copied as a pair with one name")
    func companionPairs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("from"), share = root.appendingPathComponent("share")
        for folder in [source, share] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ text: String, _ folder: URL, _ name: String) throws {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        func read(_ name: String) -> String? {
            (try? Data(contentsOf: share.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
        }
        try write("new", source, "App"); try write("new icon", source, "._App")
        try write("plain", source, "Note")
        // One name is in use, and another has only a leftover companion.
        try write("old", share, "App"); try write("old icon", share, "._Note")

        try LocalNaming.copyFiles(["._App", "App", "Note"].map { source.appendingPathComponent($0) }, into: share)
        #expect(read("App") == "old")
        #expect(read("App 2") == "new")
        #expect(read("._App 2") == "new icon")
        #expect(read("Note") == nil)
        #expect(read("Note 2") == "plain")
        #expect(read("._Note 2") == nil)
    }

    @Test("Sharing accounts without a password are found")
    func sharingAccounts() {
        #expect(SharingAccounts.firstMissingPassword([("alex", "x"), ("  ", ""), ("sam", "")]) == "sam")
        #expect(SharingAccounts.firstMissingPassword([("alex", "x"), ("", "")]) == nil)
    }

    #if os(Linux)
    @Test("The program's path in the autostart file is quoted", arguments: [
        ("/usr/bin/AfterTalk", #""/usr/bin/AfterTalk""#),
        ("/home/a b/50% $new", #""/home/a b/50%% \\$new""#),
        (#"/x\y"#, #""/x\\\\y""#),
    ])
    func autostartPath(path: String, expected: String) {
        #expect(PlatformBridge.desktopEntryArgument(path) == expected)
    }
    #endif
}

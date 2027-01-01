// AFPVolumeStateStoreTests.swift
// AFPServerTests
//
// File and directory IDs, AFP attributes, backup dates, ProDOS info and the Desktop database
// across server restarts and crashes. An ID must never come back for a different object
// (Inside AppleTalk, 2nd Ed. Ch. 13 p. 13-15).

#if !os(WASI)

import Foundation
import Testing
@testable import AFPServer
import Utilities

@Suite("Saved state of shared folders")
struct AFPVolumeStateStoreTests {
    /// A shared folder and, beside it, the directory for its store.
    private final class Fixture {
        let base: URL
        var share: URL { base.appendingPathComponent("share") }
        var stores: URL { base.appendingPathComponent("stores") }

        init() throws {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-state-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: share, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        func write(_ name: String, _ text: String = "x") throws { try Data(text.utf8).write(to: share.appendingPathComponent(name)) }

        func volume(readOnly: Bool = false, stores: URL? = nil) async -> LocalFilesystemVolume {
            let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: share, readOnly: readOnly)
            await volume.openStateStore(in: stores ?? self.stores)
            return volume
        }

        /// What `kill -9` at this moment leaves on disk, as a store directory of its own.
        func crashCopy() throws -> URL {
            let copy = base.appendingPathComponent("crash-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: stores, to: copy)
            return copy
        }

        func storeFile(_ suffix: String, in directory: URL? = nil) throws -> URL {
            let directory = directory ?? stores
            let name = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first { $0.hasSuffix(suffix) })
            return directory.appendingPathComponent(name)
        }
    }

    private func id(_ volume: LocalFilesystemVolume, _ name: String, in directory: UInt32 = 2) async throws -> UInt32 {
        try await volume.getFileDirParams(directoryID: directory, path: name).nodeID
    }

    private func mode(_ url: URL) throws -> Int {
        try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    @Test("ProDOS system files copied without a type can still start an Apple II")
    func untypedProDOSSystemFiles() async throws {
        let fixture = try Fixture()
        for name in ["BASIC.SYSTEM", "prodos", "NOTES"] {
            try Data([1]).write(to: fixture.share.appendingPathComponent(name))
        }
        let volume = await fixture.volume()
        // Type $FF (SYS), auxiliary type $2000, low byte first.
        let system = Data([0xFF, 0x00, 0x00, 0x20, 0, 0])
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "BASIC.SYSTEM").proDOSInfo == system)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "prodos").proDOSInfo == system)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "NOTES").proDOSInfo == Data(count: 6))

        // Setting only the matching Finder type keeps the auxiliary type.
        var psys = SettableFileDirParams()
        psys.bitmap = SettableFileDirParams.finderInfoBit
        psys.finderInfo = Data("PSYSpdos".utf8) + Data(count: 24)
        try await volume.setFileDirParams(directoryID: 2, path: "prodos", params: psys)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "prodos").proDOSInfo == system)

        // A type that a client set wins over the name.
        var text = SettableFileDirParams()
        text.bitmap = SettableFileDirParams.finderInfoBit
        text.finderInfo = Data("TEXTttxt".utf8) + Data(count: 24)
        try await volume.setFileDirParams(directoryID: 2, path: "BASIC.SYSTEM", params: text)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "BASIC.SYSTEM").proDOSInfo == Data([4, 0, 0, 0, 0, 0]))
    }

    // MARK: - Restart

    // MARK: - Names that differ only in case

    /// Whether `share` tells "a" from "A": usually on Linux, usually not on macOS.
    private func isCaseSensitive(_ fixture: Fixture) throws -> Bool {
        try fixture.write("probe")
        defer { try? FileManager.default.removeItem(at: fixture.share.appendingPathComponent("probe")) }
        return !FileManager.default.fileExists(atPath: fixture.share.appendingPathComponent("PROBE").path)
    }

    private func names(_ volume: LocalFilesystemVolume, _ directory: UInt32 = 2) async throws -> [String] {
        try await volume.enumerate(directoryID: directory, path: "").map(\.name).sorted()
    }

    @Test("Folders whose names differ only in case are separate, also after a restart")
    func caseTwins() async throws {
        let fixture = try Fixture()
        guard try isCaseSensitive(fixture) else { return }
        for name in ["Docs", "docs"] {
            try FileManager.default.createDirectory(at: fixture.share.appendingPathComponent(name), withIntermediateDirectories: false)
            try fixture.write("\(name)/a.txt", "in \(name)")
        }
        var volume = await fixture.volume()
        #expect(try await names(volume) == ["Docs", "docs"])
        let upper = try await id(volume, "Docs"), lower = try await id(volume, "docs")
        #expect(upper != lower)
        for (folder, text) in [(upper, "in Docs"), (lower, "in docs")] {
            let fork = try await volume.openFork(directoryID: folder, path: "a.txt", resourceFork: false, accessMode: 1)
            #expect(try await fork.read(offset: 0, length: 100) == Data(text.utf8))
            try await fork.close()
        }
        // DeleteInhibit on one of them.
        var locked = SettableFileDirParams()
        locked.bitmap = SettableFileDirParams.attributesBit
        locked.attributes = 0x8100
        try await volume.setFileDirParams(directoryID: 2, path: "Docs", params: locked)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "docs").attributes == 0)

        await volume.closeStateStore()
        volume = await fixture.volume()
        #expect(try await id(volume, "Docs") == upper)
        #expect(try await id(volume, "docs") == lower)
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "Docs").attributes == 0x0100)

        let renaming = await #expect(throws: AFPVolumeError.self) { try await volume.rename(directoryID: 2, oldPath: "docs", newName: "Docs") }
        #expect(renaming?.resultCode == AFPVolumeError.objectExists.resultCode)
        let moving = await #expect(throws: AFPVolumeError.self) { try await volume.move(directoryID: 2, path: "docs", to: 2, newName: "Docs") }
        #expect(moving?.resultCode == AFPVolumeError.objectExists.resultCode)
        try await volume.delete(directoryID: lower, path: "a.txt")
        try await volume.delete(directoryID: 2, path: "docs")
        #expect(try await names(volume) == ["Docs"])
        #expect(try await names(volume, upper) == ["a.txt"])
        await volume.closeStateStore()
    }

    @Test("A folder keeps its ID, contents and attributes when only the case of its name changes on the host", arguments: [false, true])
    func hostChangesCase(listed: Bool) async throws {
        let fixture = try Fixture()
        let volume = await fixture.volume()
        let folder = try await volume.createDirectory(directoryID: 2, name: "Foo")
        try await volume.createFile(directoryID: folder, name: "a")
        let file = try await id(volume, "a", in: folder)
        var set = SettableFileDirParams()
        set.bitmap = SettableFileDirParams.attributesBit
        set.attributes = 0x8100
        try await volume.setFileDirParams(directoryID: 2, path: "Foo", params: set)
        #expect(rename(fixture.share.path + "/Foo", fixture.share.path + "/foo") == 0)

        if listed { #expect(try await names(volume) == ["foo"]) }
        // The Mac may still use the name it knows.
        let info = try await volume.getFileDirParams(directoryID: 2, path: listed ? "foo" : "Foo")
        #expect(info.nodeID == folder)
        #expect(info.attributes == 0x0100)
        #expect(try await names(volume, folder) == ["a"])
        #expect(try await id(volume, "a", in: folder) == file)
        await volume.closeStateStore()
    }

    @Test("A new file does not get the ID of a deleted one with another case")
    func deletedAndCreatedWithAnotherCase() async throws {
        let fixture = try Fixture()
        let volume = await fixture.volume()
        try fixture.write("Foo")
        let old = try await id(volume, "Foo")
        try FileManager.default.removeItem(at: fixture.share.appendingPathComponent("Foo"))
        try await volume.createFile(directoryID: 2, name: "foo")
        #expect(try await id(volume, "foo") != old)
        await volume.closeStateStore()
    }

    @Test("Of two names that are the same to the Mac, only the one it can reach is listed")
    func accentTwins() async throws {
        let fixture = try Fixture()
        try fixture.write("caf\u{E9}", "one")
        try fixture.write("cafe\u{301}", "two")
        let entries = try FileManager.default.contentsOfDirectory(atPath: fixture.share.path)
        // macOS keeps only one of them.
        guard entries.count == 2 else { return }
        let volume = await fixture.volume()
        #expect(try await names(volume).map { Array($0.utf8) } == [Array("caf\u{E9}".utf8)])
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "").offspringCount == 1)
        try await volume.delete(directoryID: 2, path: "caf\u{E9}")
        #expect(try String(contentsOf: fixture.share.appendingPathComponent("cafe\u{301}"), encoding: .utf8) == "two")
        await volume.closeStateStore()
    }

    @Test("Names that differ in case are kept apart when their accents are characters of their own")
    func caseTwinsWithAccents() async throws {
        let fixture = try Fixture()
        try fixture.write("Cafe\u{301}", "upper")
        try fixture.write("cafe\u{301}", "lower")
        // Most Macs keep only one of them.
        guard try FileManager.default.contentsOfDirectory(atPath: fixture.share.path).count == 2 else { return }
        let volume = await fixture.volume()
        #expect(try await names(volume).count == 2)
        try await volume.delete(directoryID: 2, path: "caf\u{E9}")
        #expect(try String(contentsOf: fixture.share.appendingPathComponent("Cafe\u{301}"), encoding: .utf8) == "upper")
        #expect(try await names(volume).count == 1)
        await volume.closeStateStore()
    }

    @Test("A restart keeps IDs, attributes, backup dates, ProDOS info, comments, icons and APPL mappings")
    func restart() async throws {
        let fixture = try Fixture()
        let first = await fixture.volume()
        let folder = try await first.createDirectory(directoryID: 2, name: "Folder")
        try await first.createFile(directoryID: folder, name: "Tëst 1/2")
        var set = SettableFileDirParams()
        set.bitmap = SettableFileDirParams.attributesBit | SettableFileDirParams.backupDateBit | SettableFileDirParams.proDOSInfoBit
            | SettableFileDirParams.creationDateBit | SettableFileDirParams.modificationDateBit
        // 1995 and 1997, as seconds from 2000.
        set.creationDate = UInt32(bitPattern: -130_000_000)
        set.modificationDate = UInt32(bitPattern: -80_000_000)
        set.attributes = 0x8000 | 0x0100 // set DeleteInhibit
        set.backupDate = 0x1234_5678
        set.proDOSInfo = Data([0x04, 0x00, 0x34, 0x12, 0, 0])
        try await first.setFileDirParams(directoryID: folder, path: "Tëst 1/2", params: set)
        var rootSet = SettableFileDirParams()
        rootSet.bitmap = SettableFileDirParams.backupDateBit
        rootSet.backupDate = 77
        try await first.setFileDirParams(directoryID: 2, path: "", params: rootSet)
        let before = try await first.getFileDirParams(directoryID: folder, path: "Tëst 1/2")

        let desktop = try #require(first.desktopDatabase)
        try await desktop.setComment(nodeID: before.nodeID, comment: Data("a comment".utf8))
        try await desktop.setComment(nodeID: 2, comment: Data("root".utf8))
        let icons = (1...3).map { AFPDesktopIcon(tag: UInt32($0), bitmap: Data(repeating: UInt8($0), count: 128 * $0)) }
        for (index, icon) in icons.enumerated() {
            try await desktop.addIcon(creator: 7, fileType: UInt32(index), iconType: 1, icon: icon)
        }
        let appl = AFPApplMapping(directoryID: folder, name: "App", tag: 9)
        try await desktop.addAPPL(creator: 7, mapping: appl)
        await first.closeStateStore()

        let second = await fixture.volume()
        #expect(try await id(second, "Folder") == folder)
        let after = try await second.getFileDirParams(directoryID: folder, path: "Tëst 1/2")
        #expect(after.nodeID == before.nodeID && folder > 2 && before.nodeID > 2 && before.nodeID != folder)
        #expect(after.attributes == 0x0100 && after.backupDate == 0x1234_5678)
        #expect(before.creationDate == set.creationDate && after.creationDate == set.creationDate)
        #expect(after.modificationDate == set.modificationDate)
        #expect(after.proDOSInfo == before.proDOSInfo && after.proDOSInfo == set.proDOSInfo)
        #expect(try await second.getFileDirParams(directoryID: 2, path: "").backupDate == 77)
        await #expect(throws: AFPVolumeError.self) { try await second.delete(directoryID: folder, path: "Tëst 1/2") }

        let restored = try #require(second.desktopDatabase)
        #expect(try await restored.comment(nodeID: after.nodeID) == Data("a comment".utf8))
        #expect(try await restored.comment(nodeID: 2) == Data("root".utf8))
        for (index, icon) in icons.enumerated() {
            #expect(try await restored.icon(creator: 7, fileType: UInt32(index), iconType: 1) == icon)
            #expect(try await restored.iconInfo(creator: 7, index: UInt16(index + 1))?.fileType == UInt32(index))
        }
        #expect(try await restored.appl(creator: 7, index: 1) == appl)

        #expect(try mode(fixture.stores) == 0o700)
        #expect(try mode(fixture.storeFile(".db")) == 0o600 && mode(fixture.storeFile(".ids")) == 0o600)
    }

    @Test("A read-only volume keeps its IDs too, and nothing is written into the share")
    func readOnly() async throws {
        let fixture = try Fixture()
        try fixture.write("a")
        let first = await fixture.volume(readOnly: true)
        let before = try await id(first, "a")
        await first.closeStateStore()
        #expect(try await id(fixture.volume(readOnly: true), "a") == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.share.path) == ["a"])
    }

    @Test("Without a store directory nothing is kept and numbering starts at 3")
    func memoryOnly() async throws {
        let fixture = try Fixture()
        try fixture.write("a")
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: fixture.share)
        #expect(try await id(volume, "a") == 3)
        await volume.saveState()
        await volume.closeStateStore()
        #expect(!FileManager.default.fileExists(atPath: fixture.stores.path))
    }

    // MARK: - Crash

    @Test("After a crash no ID issued before means another object")
    func crash() async throws {
        let fixture = try Fixture()
        for name in ["a", "b", "gone", "stays"] { try fixture.write(name, name) }
        let first = await fixture.volume()
        var saved: [String: UInt32] = [:]
        for name in ["a", "b", "gone", "stays"] { saved[name] = try await id(first, name) }
        await first.saveState()
        // Copied now, because the volume saves by itself after two seconds, which a busy machine can take.
        let afterCrash = try fixture.crashCopy()

        // None of this reaches the store.
        try await first.rename(directoryID: 2, oldPath: "a", newName: "t")
        try await first.rename(directoryID: 2, oldPath: "b", newName: "a")
        try await first.rename(directoryID: 2, oldPath: "t", newName: "b")
        try await first.delete(directoryID: 2, path: "gone")
        try await first.createFile(directoryID: 2, name: "gone")
        var issued = Set(saved.values)
        for index in 0..<50 { issued.insert(try await first.createDirectory(directoryID: 2, name: "new \(index)")) }
        issued.insert(try await id(first, "gone"))
        #expect(issued.count == 4 + 50 + 1)

        let second = await fixture.volume(stores: afterCrash)
        #expect(try await id(second, "stays") == saved["stays"])
        // The two files swapped names and the third was replaced: an old ID for any of these
        // names would lead a client to the wrong file.
        for name in ["a", "b", "gone"] { #expect(try await !issued.contains(id(second, name))) }
        for index in 0..<50 { #expect(try await !issued.contains(id(second, "new \(index)"))) }
        for old in ["a", "b", "gone"] {
            await #expect(throws: AFPVolumeError.self) { _ = try await second.enumerate(directoryID: saved[old]!, path: "") }
        }
    }

    @Test("IDs are on record before they are issued, block by block")
    func reservation() throws {
        let fixture = try Fixture()
        var next: UInt32 = 0
        do {
            let (store, contents) = try AFPVolumeStateStore.open(root: fixture.share, directory: fixture.stores)
            #expect(contents.nextID > 2 && store.reservedEnd == contents.nextID + AFPVolumeStateStore.reservationBlock)
            try store.reserve(upTo: store.reservedEnd + 5)
            next = store.reservedEnd
        }
        let (store, contents) = try AFPVolumeStateStore.open(root: fixture.share, directory: fixture.stores)
        #expect(contents.nextID == next && !contents.stoppedCleanly)
        _ = store
    }

    @Test("A normal stop leaves no gap in the numbering")
    func cleanStop() async throws {
        let fixture = try Fixture()
        let first = await fixture.volume()
        let one = try await first.createDirectory(directoryID: 2, name: "one")
        await first.closeStateStore()
        #expect(try await fixture.volume().createDirectory(directoryID: 2, name: "two") == one + 1)
    }

    @Test("A finished store is free for the next server at once, and a late save leaves it alone")
    func finishReleases() async throws {
        let fixture = try Fixture()
        let (first, contents) = try AFPVolumeStateStore.open(root: fixture.share, directory: fixture.stores)
        try await first.finish(AFPVolumeState(), next: contents.nextID)

        // `first` is still referenced below, as it is by its own queue just after it finished.
        let (second, reopened) = try AFPVolumeStateStore.open(root: fixture.share, directory: fixture.stores)
        #expect(reopened.stoppedCleanly && reopened.nextID == contents.nextID)
        let file = try fixture.storeFile(".db"), bytes = try Data(contentsOf: file)
        var late = AFPVolumeState()
        late.desktop.comments = [2: Data("late".utf8)]
        _ = try await first.write(late)
        #expect(try Data(contentsOf: file) == bytes)
        _ = try await second.write(late)
        #expect(try Data(contentsOf: file) != bytes)
    }

    // MARK: - Damage

    @Test("A damaged store is kept aside and the folder is served with new IDs", arguments: [
        "truncated", "one byte changed", "garbage", "empty", "a link", "too large",
    ])
    func damagedContents(_ damage: String) async throws {
        let fixture = try Fixture()
        for index in 0..<20 { try fixture.write("f\(index)") }
        let first = await fixture.volume()
        let old = Set(try await first.enumerate(directoryID: 2, path: "").map(\.nodeID))
        await first.closeStateStore()

        let file = try fixture.storeFile(".db")
        var bytes = try Data(contentsOf: file)
        switch damage {
        case "truncated": bytes = bytes.prefix(bytes.count / 2)
        case "one byte changed": bytes[bytes.count / 2] ^= 0x10
        case "garbage": bytes = Data((0..<5000).map { _ in UInt8.random(in: 0...255) })
        case "empty": bytes = Data()
        default: break
        }
        try bytes.write(to: file)
        if damage == "a link" {
            try FileManager.default.moveItem(at: file, to: fixture.base.appendingPathComponent("elsewhere"))
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: fixture.base.appendingPathComponent("elsewhere"))
        }
        if damage == "too large" {
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 1 << 40)
            try handle.close()
        }

        let second = await fixture.volume()
        let new = Set(try await second.enumerate(directoryID: 2, path: "").map(\.nodeID))
        #expect(new.count == 20 && new.isDisjoint(with: old))
        _ = try fixture.storeFile(".db.damaged")
        // And it is saved again from here on.
        await second.closeStateStore()
        let third = await fixture.volume()
        #expect(try await Set(third.enumerate(directoryID: 2, path: "").map(\.nodeID)) == new)
    }

    @Test("A damaged ID record does not make old IDs come back")
    func damagedRecord() async throws {
        let fixture = try Fixture()
        try fixture.write("a")
        let first = await fixture.volume()
        let old = try await id(first, "a")
        await first.saveState()
        let unsaved = try await first.createDirectory(directoryID: 2, name: "unsaved")
        let copy = try fixture.crashCopy()
        try Data("not a record".utf8).write(to: fixture.storeFile(".ids", in: copy))

        // The new start is random, so one attempt could be right by luck.
        for attempt in 0..<20 {
            let again = fixture.base.appendingPathComponent("attempt \(attempt)")
            try FileManager.default.copyItem(at: copy, to: again)
            let second = await fixture.volume(stores: again)
            #expect(try await id(second, "a") == old)
            let next = try await second.createDirectory(directoryID: 2, name: "next \(attempt)")
            #expect(max(next, unsaved) - min(next, unsaved) > AFPVolumeStateStore.reservationBlock)
            await second.closeStateStore()
        }
    }

    @Test("A well-formed store with impossible contents is refused")
    func plantedContents() {
        let identity = AFPHostIdentity(inode: 1, created: 1, kind: 8)
        func decodes(_ nodeID: UInt32, _ path: String) -> Bool {
            var state = AFPVolumeState()
            state.nodeIDs = [[1]: nodeID]
            state.paths = [nodeID: path]
            state.identities = [nodeID: identity]
            return AFPVolumeStateStore.decode(AFPVolumeStateStore.encode(state, limits: .init()), limits: .init()) != nil
        }
        #expect(decodes(3, "folder/file"))
        for path in ["../x", "a/../../x", "/etc/passwd", "a//b", ".", "", "a/", "a\0b"] { #expect(!decodes(3, path)) }
        for nodeID in [0, 1, AFPVolumeStateStore.maxNodeID, .max] as [UInt32] { #expect(!decodes(nodeID, "a")) }
        #expect(!decodes(2, "a"))
    }

    @Test("The saved state is bounded; folders and set values are kept first")
    func bounded() throws {
        var state = AFPVolumeState()
        for index in 0..<100 as Range<UInt32> {
            let key = [UInt8(index)]
            state.nodeIDs[key] = index + 3
            state.paths[index + 3] = "f\(index)"
            state.identities[index + 3] = AFPHostIdentity(inode: 1, created: 1, kind: index < 5 ? 4 : 8)
            if index >= 95 { state.attributes[key] = 1 }
        }
        let limits = AFPVolumeStateStore.Limits(maxNodes: 10)
        let decoded = try #require(AFPVolumeStateStore.decode(AFPVolumeStateStore.encode(state, limits: limits), limits: limits))
        #expect(Set(decoded.nodes.map(\.nodeID)) == Set(3..<8).union(98..<103))
        #expect(AFPVolumeStateStore.decode(AFPVolumeStateStore.encode(state, limits: .init()), limits: limits) == nil)
    }

    // MARK: - Place and Lock

    @Test("A second server on the same folder runs from memory and leaves the store alone")
    func secondServer() async throws {
        let fixture = try Fixture()
        try fixture.write("a")
        let first = await fixture.volume()
        let kept = try await id(first, "a")
        await first.saveState()
        let file = try fixture.storeFile(".db"), bytes = try Data(contentsOf: file)

        let second = await fixture.volume()
        let other = try await second.createDirectory(directoryID: 2, name: "b")
        #expect(other != kept && other > 3)
        await second.saveState()
        await second.closeStateStore()
        #expect(try Data(contentsOf: file) == bytes)

        await first.closeStateStore()
        #expect(try await id(fixture.volume(), "a") == kept)
    }

    @Test("A store inside the shared folder works, and clients cannot see, open, replace or move it", arguments: [false, true])
    func storeInsideShare(throughLink: Bool) async throws {
        let fixture = try Fixture()
        try fixture.write("a")
        let link = fixture.base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.share)
        let stores = (throughLink ? link : fixture.share).appendingPathComponent("Library/Stores")

        let first = await fixture.volume(stores: stores)
        let kept = try await id(first, "a"), library = try await id(first, "Library")
        await first.closeStateStore()

        let volume = await fixture.volume(stores: stores)
        #expect(try await id(volume, "a") == kept)
        #expect(try await id(volume, "Library") == library)
        let folder = try await volume.getFileDirParams(directoryID: 2, path: "Library")
        #expect(folder.offspringCount == 0)
        #expect(try await volume.enumerate(directoryID: library, path: "").isEmpty)

        let denied = AFPVolumeError.accessDenied.resultCode
        func expectDenied(_ operation: () async throws -> Void) async {
            let error = await #expect(throws: AFPVolumeError.self) { try await operation() }
            #expect(error?.resultCode == denied)
        }
        await expectDenied { _ = try await volume.getFileDirParams(directoryID: library, path: "Stores") }
        await expectDenied { _ = try await volume.enumerate(directoryID: library, path: "Stores") }
        await expectDenied { _ = try await volume.createDirectory(directoryID: library, name: "Stores") }
        await expectDenied { try await volume.createFile(directoryID: library, name: "Stores") }
        await expectDenied { try await volume.rename(directoryID: library, oldPath: "Stores", newName: "Other") }
        await expectDenied { try await volume.delete(directoryID: library, path: "Stores") }
        // Moving a folder around it would do the same.
        await expectDenied { try await volume.rename(directoryID: 2, oldPath: "Library", newName: "Other") }
        let elsewhere = try await volume.createDirectory(directoryID: 2, name: "Elsewhere")
        await expectDenied { try await volume.move(directoryID: 2, path: "Library", to: elsewhere, newName: "Library") }
        // Everything else beside it works.
        try await volume.createFile(directoryID: library, name: "Notes")
        try await volume.rename(directoryID: library, oldPath: "Notes", newName: "Letters")
        #expect(try await volume.enumerate(directoryID: library, path: "").map(\.name) == ["Letters"])
        await volume.closeStateStore()
    }

    @Test("A folder that holds the stores of other folders hides them without a store of its own")
    func hiddenWithoutOwnStore() async throws {
        let fixture = try Fixture()
        let stores = fixture.share.appendingPathComponent("Stores")
        let first = await fixture.volume(stores: stores)
        let second = await fixture.volume(stores: stores) // the store is in use
        #expect(try await second.enumerate(directoryID: 2, path: "").isEmpty)
        await #expect(throws: AFPVolumeError.self) { _ = try await second.enumerate(directoryID: 2, path: "Stores") }
        await first.closeStateStore()
    }

    #if os(Linux)
    @Test("The creation date stays when the file is written")
    func creationDateIsStable() async throws {
        let fixture = try Fixture()
        try fixture.write("a")
        let volume = await fixture.volume()
        let before = try await volume.getFileDirParams(directoryID: 2, path: "a").creationDate
        try await Task.sleep(for: .milliseconds(1100))
        let handle = try FileHandle(forWritingTo: fixture.share.appendingPathComponent("a"))
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        #expect(try await volume.getFileDirParams(directoryID: 2, path: "a").creationDate == before)
    }
    #endif

    // MARK: - Changes to the Tree

    @Test("Renamed and moved objects keep ID and comment; deleted ones lose them")
    func treeChanges() async throws {
        let fixture = try Fixture()
        let first = await fixture.volume()
        let old = try await first.createDirectory(directoryID: 2, name: "old")
        let target = try await first.createDirectory(directoryID: 2, name: "target")
        try await first.createFile(directoryID: old, name: "file")
        try await first.createFile(directoryID: 2, name: "deleted")
        let file = try await id(first, "file", in: old), deleted = try await id(first, "deleted")
        let desktop = try #require(first.desktopDatabase)
        try await desktop.setComment(nodeID: file, comment: Data("moves".utf8))
        try await desktop.setComment(nodeID: deleted, comment: Data("goes".utf8))
        await first.saveState()

        try await first.rename(directoryID: 2, oldPath: "old", newName: "new")
        try await first.move(directoryID: 2, path: "new", to: target, newName: "new")
        try await first.delete(directoryID: 2, path: "deleted")
        #expect(try await desktop.comment(nodeID: deleted) == nil)
        try await first.createFile(directoryID: 2, name: "deleted")
        await first.closeStateStore()

        let second = await fixture.volume()
        #expect(try await id(second, "new", in: target) == old)
        #expect(try await id(second, "file", in: old) == file)
        let restored = try #require(second.desktopDatabase)
        #expect(try await restored.comment(nodeID: file) == Data("moves".utf8))
        let recreated = try await id(second, "deleted")
        #expect(recreated != deleted)
        #expect(try await restored.comment(nodeID: recreated) == nil)
    }

    @Test("What host programs did while the server was stopped: gone files are dropped, replaced ones get a new ID and keep their comment")
    func hostChanges() async throws {
        let fixture = try Fixture()
        for name in ["gone", "replaced", "edited"] { try fixture.write(name) }
        let first = await fixture.volume()
        let gone = try await id(first, "gone"), replaced = try await id(first, "replaced"), edited = try await id(first, "edited")
        let desktop = try #require(first.desktopDatabase)
        try await desktop.setComment(nodeID: replaced, comment: Data("comment".utf8))
        try await desktop.setComment(nodeID: gone, comment: Data("lost".utf8))
        await first.closeStateStore()

        try FileManager.default.removeItem(at: fixture.share.appendingPathComponent("gone"))
        // As an editor saves: a new file renamed over the old one.
        try fixture.write("new")
        _ = rename(fixture.share.appendingPathComponent("new").path, fixture.share.appendingPathComponent("replaced").path)
        let handle = try FileHandle(forWritingTo: fixture.share.appendingPathComponent("edited"))
        try handle.write(contentsOf: Data("longer than before".utf8))
        try handle.close()

        let second = await fixture.volume()
        #expect(try await id(second, "edited") == edited)
        let new = try await id(second, "replaced")
        #expect(new != replaced && new != gone)
        let restored = try #require(second.desktopDatabase)
        #expect(try await restored.comment(nodeID: new) == Data("comment".utf8))
        #expect(try await restored.comment(nodeID: gone) == nil)
    }

    @Test("A file a client creates under a name a host program freed gets an ID of its own")
    func freedName() async throws {
        let fixture = try Fixture()
        try fixture.write("a")
        try fixture.write("b")
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: fixture.share)
        let a = try await id(volume, "a"), b = try await id(volume, "b")
        try FileManager.default.removeItem(at: fixture.share.appendingPathComponent("a"))
        try await volume.createFile(directoryID: 2, name: "a")
        #expect(try await id(volume, "a") != a)
        try FileManager.default.removeItem(at: fixture.share.appendingPathComponent("b"))
        try await volume.rename(directoryID: 2, oldPath: "a", newName: "b")
        #expect(try await id(volume, "b") != b)
        await #expect(throws: AFPVolumeError.self) { _ = try await volume.enumerate(directoryID: b, path: "") }
    }

    // MARK: - Server

    @Test("The server opens the stores of its volumes, also of ones added later, and saves them at stop")
    func server() async throws {
        let fixture = try Fixture(), added = try Fixture()
        try fixture.write("a")
        try added.write("b")

        func run() async throws -> [UInt32] {
            let config = AFPServerConfig.build(
                serverName: "S", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, volumeStateDirectory: fixture.stores
            )
            let one = LocalFilesystemVolume(name: "One", volumeID: 1, rootPath: fixture.share)
            let two = LocalFilesystemVolume(name: "Two", volumeID: 2, rootPath: added.share)
            let server = try await AFPServerCore(config: config, volumes: [one])
            let running = Task { try await server.start() }
            await server.waitUntilListening()
            await server.addVolume(two)
            let ids = [try await id(one, "a"), try await id(two, "b")]
            await server.removeVolume(volumeID: 2)
            // `aft afp serve` exits when `start()` returns: everything must be saved by then.
            let stopping = Task { await server.stop() }
            try await running.value
            let (store, contents) = try AFPVolumeStateStore.open(root: fixture.share, directory: fixture.stores)
            #expect(contents.stoppedCleanly)
            try store.reserve(upTo: contents.nextID)
            await stopping.value
            return ids
        }
        let first = try await run()
        #expect(try await run() == first)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.stores.path).count == 4)
    }

    // MARK: - Links

    @Test("A link and its target keep separate IDs, items reached through it too, before and after a restart")
    func links() async throws {
        let fixture = try Fixture()
        let manager = FileManager.default
        for folder in ["Photos", "Other"] {
            try manager.createDirectory(at: fixture.share.appendingPathComponent(folder), withIntermediateDirectories: true)
            try fixture.write(folder + "/One.jpg", folder)
        }
        let album = fixture.share.appendingPathComponent("Album").path
        try manager.createSymbolicLink(atPath: album, withDestinationPath: "Photos")
        try manager.createSymbolicLink(atPath: fixture.share.appendingPathComponent("Alias.jpg").path, withDestinationPath: "Photos/One.jpg")

        let paths = ["Photos", "Album", "Alias.jpg", "Photos/One.jpg", "Album/One.jpg"]
        func ids(_ volume: LocalFilesystemVolume) async throws -> [UInt32] {
            var result: [UInt32] = []
            for path in paths {
                let parts = path.split(separator: "/").map(String.init)
                let parent = parts.count > 1 ? try await id(volume, parts[0]) : 2
                result.append(try await id(volume, parts[parts.count - 1], in: parent))
            }
            // Listing a folder gives the same IDs as asking for each item.
            for (index, folder) in [(3, result[0]), (4, result[1])] {
                for item in try await volume.enumerate(directoryID: folder, path: "") {
                    #expect(item.nodeID == result[index] && item.parentDirectoryID == folder)
                }
            }
            return result
        }
        let first = await fixture.volume()
        let before = try await ids(first)
        #expect(Set(before).count == paths.count)
        let desktop = try #require(first.desktopDatabase)
        try await desktop.setComment(nodeID: before[1], comment: Data("link".utf8))
        await first.closeStateStore()

        let second = await fixture.volume()
        #expect(try await ids(second) == before)
        let restored = try #require(second.desktopDatabase)
        #expect(try await restored.comment(nodeID: before[1]) == Data("link".utf8))
        #expect(try await restored.comment(nodeID: before[0]) == nil)
        await second.closeStateStore()

        // Pointed elsewhere while the server was stopped, the link shows other objects.
        try manager.removeItem(atPath: album)
        try manager.createSymbolicLink(atPath: album, withDestinationPath: "Other")
        let third = await fixture.volume()
        let after = try await ids(third)
        #expect(after[0] == before[0] && after[2] == before[2] && after[3] == before[3])
        #expect(!before.contains(after[1]) && !before.contains(after[4]) && Set(after).count == paths.count)

        // Deleting the link leaves its target alone.
        try await third.delete(directoryID: 2, path: "Album")
        #expect(try await id(third, "One.jpg", in: after[0]) == before[3])
        await third.closeStateStore()
    }

    @Test("A name with a separator and an accent after it is refused")
    func separatorWithAccent() async throws {
        let fixture = try Fixture()
        let volume = await fixture.volume()
        let folder = try await volume.createDirectory(directoryID: 2, name: "Folder")
        await #expect(throws: AFPVolumeError.self) { try await volume.createFile(directoryID: folder, name: "..:\u{301}x") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.share.path).filter { !$0.hasPrefix(".") } == ["Folder"])
        await volume.closeStateStore()
    }

    // MARK: - Guest Access

    @Test("Guests cannot write unless a share says so")
    func guestDefault() throws {
        #expect(AFPVolumeAccess().guestReadOnly && AFPVolumeAccess().guestAllowed)
        #expect(AFPServerConfig(serverName: "S").access(for: 9).guestReadOnly)
        #expect(AFPSharedVolumeConfig(name: "A", path: "/a").guestReadOnly)
        let saved = Data(#"{"id":"\#(UUID().uuidString)","name":"A","path":"/a"}"#.utf8)
        #expect(try JSONDecoder().decode(AFPSharedVolumeConfig.self, from: saved).guestReadOnly)
        func level(guest: Bool) -> AFPShareAccessLevel {
            AFPVolumeAccess().effectiveAccess(origin: .localLAN, username: guest ? nil : "u", isGuest: guest, volumeReadOnly: false)
        }
        #expect(level(guest: true) == .readOnly && level(guest: false) == .readWrite)
    }
}

#endif

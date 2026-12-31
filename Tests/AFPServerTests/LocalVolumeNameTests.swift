// LocalVolumeNameTests.swift
// Names, locks and quota of a shared folder that host programs change too.

import AFPProtocol
@testable import AFPServer
import Foundation
import Testing

@Suite("Shared folder: names, locks and quota")
struct LocalVolumeNameTests {
    private func withVolume(
        _ body: (LocalFilesystemVolume, URL) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(LocalFilesystemVolume(
            name: "Names", volumeID: 1, rootPath: root
        ), root)
    }

    @Test("A name that starts with a combining accent stays in its folder")
    func combiningMark() async throws {
        #expect(LocalFilesystemVolume.parentPath("a/\u{301}x") == "a")
        #expect(LocalFilesystemVolume.leaf("a/\u{301}x") == "\u{301}x")
        #expect(LocalFilesystemVolume.isInside("a/\u{301}x", "a"))
        #expect(!LocalFilesystemVolume.isInside("ab", "a"))
        #expect(LocalFilesystemVolume.parentPath("a") == "")

        try await withVolume { volume, root in
            let folder = try await volume.createDirectory(directoryID: 2, name: "Folder")
            try Data("1".utf8).write(to: root.appendingPathComponent("Folder/\u{301}x"))
            try await volume.rename(directoryID: folder, oldPath: "\u{301}x", newName: "plain")
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["Folder"])
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Folder/plain").path))
        }
    }

    @Test("A new file or folder does not get the resource fork of a deleted one")
    func orphanSidecar() async throws {
        try await withVolume { volume, root in
            for name in ["file", "folder"] {
                try Data("old fork".utf8).write(to: root.appendingPathComponent("._\(name)"))
            }
            try await volume.createFile(directoryID: 2, name: "file")
            _ = try await volume.createDirectory(directoryID: 2, name: "folder")
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["file", "folder"])
        }
    }

    @Test("A host folder with the name of a resource fork file is left alone")
    func folderInPlaceOfSidecar() async throws {
        try await withVolume { volume, root in
            let folder = root.appendingPathComponent("._file")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("keep".utf8).write(to: folder.appendingPathComponent("inside"))
            _ = try? await volume.createFile(directoryID: 2, name: "file")
            #expect(try Data(contentsOf: folder.appendingPathComponent("inside")) == Data("keep".utf8))
        }
    }

    @Test("A link left in place of a resource fork is removed, and what it points to is kept")
    func linkInPlaceOfSidecar() async throws {
        try await withVolume { volume, root in
            let target = root.appendingPathComponent("target")
            try Data("other".utf8).write(to: target)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("._file"), withDestinationURL: target)
            try await volume.createFile(directoryID: 2, name: "file")
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["file", "target"])
            #expect(try Data(contentsOf: target) == Data("other".utf8))
        }
    }

    @Test("RenameInhibit holds for moves that rename, and for every move of a folder")
    func renameInhibitOnMove() async throws {
        try await withVolume { volume, root in
            let target = try await volume.createDirectory(directoryID: 2, name: "Target")
            _ = try await volume.createDirectory(directoryID: 2, name: "Locked")
            try await volume.createFile(directoryID: 2, name: "file")
            var locked = SettableFileDirParams()
            locked.bitmap = SettableFileDirParams.attributesBit
            locked.attributes = 0x8080
            for name in ["file", "Locked"] {
                try await volume.setFileDirParams(directoryID: 2, path: name, params: locked)
            }
            func result(_ name: String, as newName: String) async -> Int32? {
                do {
                    try await volume.move(directoryID: 2, path: name, to: target, newName: newName)
                    return nil
                } catch {
                    return (error as? AFPVolumeError)?.resultCode
                }
            }
            #expect(await result("Locked", as: "Locked") == AFPResultCode.objectLocked.rawValue)
            #expect(await result("file", as: "other") == AFPResultCode.objectLocked.rawValue)
            #expect(await result("file", as: "file") == nil)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Target/file").path))
        }
    }

    @Test("Usage is kept up to date without reading the whole share again")
    func quotaUsage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aft-quota-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(count: 1000).write(to: root.appendingPathComponent("a"))
        let tracker = VolumeQuotaTracker(rootPath: root, quotaMegabytes: 1)
        #expect(tracker.usedBytes() == 1000)
        try tracker.reserveGrowth(500)
        tracker.recordShrink(100)
        try Data(count: 5000).write(to: root.appendingPathComponent("b"))
        #expect(tracker.usedBytes() == 1400)
        #expect(tracker.usedBytes(maxAge: .zero) == 6000)
        tracker.markDirty()
        #expect(tracker.usedBytes() == 6000)
    }
}

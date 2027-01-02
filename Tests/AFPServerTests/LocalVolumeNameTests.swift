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

    @Test("Names in a folder that a browser shares are ones that Chromium accepts, and come back as they were")
    func browserFolderNames() throws {
        let written = [
            ".Notes": "%2eNotes", "Notes 1/2": "Notes 1%2f2", "Icon\r": "Icon%0d", "What?": "What%3f", "end.": "end%2e",
            " a ": "%20a%20", "~a~": "%7ea%7e", "a~b": "a~b", "100%": "100%", "Save%20As": "Save%20As", "%2eNotes": "%252eNotes",
            "%252E": "%25252E", "Part%2FSerial": "Part%252FSerial", "a%2Fb": "a%252Fb", "a%20": "a%2520", "%20.": "%2520%2e", "%25.": "%25%2e", "%": "%",
            "caf\u{e9}.txt": "caf\u{e9}.txt", ".DS_Store": "%2eDS_Store", "._a": "%2e_a", "...": "%2e.%2e",
        ]
        for (macName, hostName) in written {
            #expect(try AFPBrowserFolderName.element(macName) == hostName)
            #expect(AFPBrowserFolderName.macName(hostName) == macName)
        }
        #expect(["a:b", "%2e", "%2e%2e"].map(AFPBrowserFolderName.macName) == ["a/b", "%2e", "%2e%2e"])
        // Names from programs on the host stay what they are.
        for name in ["a%00b", "Save%20As", "100%"] { #expect(AFPBrowserFolderName.macName(name) == name) }
        // A disk may take both spellings of a code for one file, which then needs one Mac name.
        #expect(["Part%2FSerial", "%2ENotes"].map(AFPBrowserFolderName.macName) == ["Part/Serial", ".Notes"])
        let pairs = ["%2e", "%252e", "Part%2fA", "Part:A", ".env", "b"]
        #expect(AFPHostName.listed(pairs, macName: AFPBrowserFolderName.macName, hostName: AFPBrowserFolderName.hostName)
            == ["%252e", "Part%2fA", "b"])
        #expect(AFPHostName.listed([":2fNotes", ":2f2fNotes", ":2EA", "e\u{301}", "\u{e9}"])
            == [":2f2fNotes", ":2EA", "e\u{301}", "\u{e9}"])
        for name in ["", ".", "..", "a:b", "a\0"] {
            #expect(throws: AFPVolumeError.self) { try AFPBrowserFolderName.element(name) }
        }
    }

    @Test("A folder that holds only a folder called .DS_Store is not empty")
    func hiddenSubfolder() async throws {
        try await withVolume { volume, root in
            let inner = root.appendingPathComponent("Archive/.DS_Store")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: inner.appendingPathComponent("notes.txt"))
            await #expect(throws: AFPVolumeError.self) { try await volume.delete(directoryID: 2, path: "Archive") }
            #expect(FileManager.default.fileExists(atPath: inner.appendingPathComponent("notes.txt").path))
        }
    }

    @Test("Names that start with a period are kept, listed and apart from hidden host files")
    func periodNames() async throws {
        for name in [".Notes", "/2eNotes", "/2fx", "/2Ex", "/2F2e", "/2f2Fa", "/2", "a/b", ".DS_Store", ".\u{301}x", "plain"] {
            #expect(AFPHostName.macName(AFPHostName.hostName(name)) == name)
        }
        // A disk that ignores case must not take one for the other.
        #expect(AFPHostName.hostName("/2ENotes").lowercased() != AFPHostName.hostName(".Notes").lowercased())
        // Host names that are no code of ours keep their own name, and a name listed twice would hide a file.
        #expect(AFPHostName.macName(":2fNotes") == "/2fNotes")
        #expect([":2E", ":2e."].map(AFPHostName.macName) == ["/2E", "/2e."])
        try await withVolume { volume, root in
            for name in [":Notes", ":2fNotes", ":2eDup", ":2EDup"] {
                try Data(name.utf8).write(to: root.appendingPathComponent(name))
            }
            let listed = try await volume.enumerate(directoryID: 2, path: "").map(\.name).sorted()
            #expect(listed == [".Dup", "/2fNotes", "/Notes"])
            try await volume.delete(directoryID: 2, path: "/2fNotes")
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(":Notes").path))
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(":2fNotes").path))
        }
        try await withVolume { volume, root in
            func names() async throws -> [String] {
                try await volume.enumerate(directoryID: 2, path: "").map(\.name).sorted()
            }
            try Data("secret".utf8).write(to: root.appendingPathComponent(".Notes"))
            try await volume.createFile(directoryID: 2, name: "Notes")
            try await volume.rename(directoryID: 2, oldPath: "Notes", newName: ".Notes")
            #expect(try await names() == [".Notes"])
            #expect(try Data(contentsOf: root.appendingPathComponent(".Notes")) == Data("secret".utf8))

            // Not the resource fork of "doc", so it stays when "doc" is made.
            try await volume.createFile(directoryID: 2, name: "._doc")
            try await volume.createFile(directoryID: 2, name: "doc")
            _ = try await volume.createDirectory(directoryID: 2, name: ".git")
            #expect(try await names() == ["._doc", ".Notes", ".git", "doc"].sorted())
            try await volume.delete(directoryID: 2, path: ".Notes")
            for name in [".Notes", "/2eNotes"] {
                await #expect(throws: AFPVolumeError.self) {
                    _ = try await volume.openFork(directoryID: 2, path: name, resourceFork: false, accessMode: 1)
                }
            }
            #expect(try await names() == ["._doc", ".git", "doc"])
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(".Notes").path))
        }
    }

    @Test("Errors of the host get the AFP result that fits", arguments: [
        (EACCES, AFPResultCode.accessDenied), (EPERM, .accessDenied), (EROFS, .accessDenied),
        (ENOSPC, .diskFull), (EDQUOT, .diskFull), (ENOENT, .objectNotFound), (EEXIST, .objectExists), (EIO, .miscErr),
    ])
    func hostErrors(code: Int32, result: AFPResultCode) throws {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [NSUnderlyingErrorKey: posix])
        #expect(AFPVolumeError(hostErrno: code, "x").resultCode == result.rawValue)
        #expect(AFPVolumeError(hostError: posix, "x").resultCode == result.rawValue)
        #expect(AFPVolumeError(hostError: wrapped, "x").resultCode == result.rawValue)
    }

    /// Permissions don't hold for root, so this runs only without it.
    @Test("What the host's permissions refuse is AccessDenied", .enabled(if: getuid() != 0))
    func permissionDenied() async throws {
        try await withVolume { volume, root in
            let manager = FileManager.default
            let folder = try await volume.createDirectory(directoryID: 2, name: "Locked")
            let path = root.appendingPathComponent("Locked")
            try Data("x".utf8).write(to: path.appendingPathComponent("file"))
            try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path.appendingPathComponent("file").path)
            try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: path.path)
            defer { try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path) }

            func result(_ action: () async throws -> Void) async -> Int32? {
                do { try await action() } catch { return (error as? AFPVolumeError)?.resultCode }
                return nil
            }
            #expect(await result { try await volume.createFile(directoryID: folder, name: "new") } == AFPResultCode.accessDenied.rawValue)
            #expect(await result { _ = try await volume.createDirectory(directoryID: folder, name: "new") } == AFPResultCode.accessDenied.rawValue)
            #expect(await result { try await volume.delete(directoryID: folder, path: "file") } == AFPResultCode.accessDenied.rawValue)
            #expect(await result {
                _ = try await volume.openFork(directoryID: folder, path: "file", resourceFork: false, accessMode: 1)
            } == AFPResultCode.accessDenied.rawValue)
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

    @Test("A renamed or moved item does not get the resource fork and type of a file that a host program deleted", arguments: [false, true])
    func orphanSidecarAtNewName(hasOwnType: Bool) async throws {
        try await withVolume { volume, root in
            func setType(_ type: String, _ directory: UInt32, _ name: String) async throws {
                var params = SettableFileDirParams()
                params.bitmap = SettableFileDirParams.finderInfoBit
                params.finderInfo = Data(type.utf8) + Data(count: 24)
                try await volume.setFileDirParams(directoryID: directory, path: name, params: params)
            }
            let folder = try await volume.createDirectory(directoryID: 2, name: "Folder")
            for (name, directory, oldName) in [("renamed", 2, "a"), ("moved", folder, "b")] {
                try await volume.createFile(directoryID: 2, name: name)
                try await setType("APPLold!", 2, name)
                try FileManager.default.removeItem(at: root.appendingPathComponent(name))
                // macOS keeps the type with the file itself, so put a second file there on every system.
                try Data("old fork".utf8).write(to: root.appendingPathComponent("._\(name)"))
                try Data("text".utf8).write(to: root.appendingPathComponent(directory == 2 ? oldName : "Folder/\(oldName)"))
                if hasOwnType { try await setType("TEXTttxt", directory, oldName) }
            }
            try await volume.rename(directoryID: 2, oldPath: "a", newName: "renamed")
            try await volume.move(directoryID: folder, path: "b", to: 2, newName: "moved")
            for name in ["renamed", "moved"] {
                let type = try await volume.getFileDirParams(directoryID: 2, path: name).finderInfo.prefix(8)
                #expect(hasOwnType ? type == Data("TEXTttxt".utf8) : type != Data("APPLold!".utf8))
                let sidecar = try? Data(contentsOf: root.appendingPathComponent("._\(name)"))
                #expect(sidecar != Data("old fork".utf8))
            }
        }
    }

    @Test("A host folder named like a resource fork survives when a file gets the name that it belongs to")
    func hostFolderNamedLikeSidecar() async throws {
        try await withVolume { volume, root in
            let inside = root.appendingPathComponent("._b/keep")
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            try Data("text".utf8).write(to: root.appendingPathComponent("a"))
            try await volume.rename(directoryID: 2, oldPath: "a", newName: "b")
            #expect(FileManager.default.fileExists(atPath: inside.path))
            // With a resource fork of its own, a file cannot have that name. It stays where it was.
            try Data("text".utf8).write(to: root.appendingPathComponent("b"))
            try Data("fork".utf8).write(to: root.appendingPathComponent("._c"))
            try Data("text".utf8).write(to: root.appendingPathComponent("c"))
            try await volume.delete(directoryID: 2, path: "b")
            await #expect(throws: AFPVolumeError.self) { try await volume.rename(directoryID: 2, oldPath: "c", newName: "b") }
            #expect(FileManager.default.fileExists(atPath: inside.path))
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("c").path))
        }
    }

    @Test("A type that a program on this computer gives a file is seen after a client has set one")
    func finderInfoChangedOnHost() async throws {
        try await withVolume { volume, root in
            try await volume.createFile(directoryID: 2, name: "Note")
            var params = SettableFileDirParams()
            params.bitmap = SettableFileDirParams.finderInfoBit
            params.finderInfo = Data("TEXTttxt".utf8) + Data(count: 24)
            try await volume.setFileDirParams(directoryID: 2, path: "Note", params: params)
            // Another server for the same folder writes to the same place that other programs do.
            let host = LocalFilesystemVolume(name: "Names", volumeID: 1, rootPath: root)
            params.finderInfo = Data("TEXTMSWD".utf8) + Data(count: 24)
            try await host.setFileDirParams(directoryID: 2, path: "Note", params: params)
            let seen = try await volume.getFileDirParams(directoryID: 2, path: "Note").finderInfo
            #expect(Data(seen.prefix(8)) == Data("TEXTMSWD".utf8))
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

import ClassicMacArchives
import Foundation
import Testing
import ClassicMacFormats
@testable import AfterTalkGUI

@Suite("Downloads in the browser version")
struct BrowserDownloadTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func write(_ path: String, _ text: String, resourceFork: Data = Data()) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if !resourceFork.isEmpty {
            try AppleDouble.build(finderInfo: nil, resourceFork: resourceFork)
                .write(to: DiskImageSession.appleDoubleURL(for: url))
        }
        return url
    }

    @Test("A plain file is downloaded as it is")
    func plainFile() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try write("Notes.txt", "hello")
        let expected = BrowserDownload(name: "Notes.txt", data: Data("hello".utf8))
        #expect(try BrowserDownload.file(file) == expected)
        #expect(try BrowserDownload.contents(of: folder) == expected)
    }

    @Test("A file with a resource fork keeps it in a Mac zip archive")
    func resourceFork() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let fork = Data((0..<300).map { UInt8($0 % 251) })
        let file = try write("SimpleText", "", resourceFork: fork)
        let download = try BrowserDownload.file(file)
        #expect(download.name == "SimpleText.zip")
        let entries = try MacZipArchive.parse(download.data).entries
        #expect(entries.map(\.name) == ["SimpleText"])
        #expect(entries.first?.resourceFork == fork)
    }

    @Test("A folder is downloaded once, with its folders and resource forks")
    func wholeFolder() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try write("Games/Read Me", "one")
        _ = try write("Games/Sub/Read Me", "two", resourceFork: Data([1, 2, 3]))
        _ = try write("Games/._Assets/Logo", "three")
        let download = try #require(try BrowserDownload.contents(of: folder))
        #expect(download.name == "Games.zip")
        let files = try MacZipArchive.parse(download.data).entries.filter { !$0.isDirectory }
        #expect(Set(files.map(\.relativePath)) == ["Games/Read Me", "Games/Sub/Read Me", "Games/._Assets/Logo"])
        #expect(files.first { $0.relativePath == "Games/Sub/Read Me" }?.resourceFork == Data([1, 2, 3]))
    }

    @Test("An empty export downloads nothing")
    func empty() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try BrowserDownload.contents(of: folder) == nil)
    }
}

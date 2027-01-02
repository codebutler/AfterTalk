// BrowserDownload.swift
// AfterTalkGUI
//
// Turns files exported in the browser version into one download.

import ClassicMacArchives
import Foundation
import ClassicMacFormats

/// A file as the browser saves it. A download has no resource fork and there are no folders, so
/// everything but a single plain file becomes one `.zip` with the Mac parts in `__MACOSX`, which the
/// Finder puts back together and other systems open too.
struct BrowserDownload: Equatable {
    let name: String
    let data: Data

    /// `file`, whose resource fork and Finder info are in an AppleDouble file (`._name`) beside it.
    static func file(_ file: URL) throws -> BrowserDownload {
        let entry = try entry(for: file, path: [file.lastPathComponent])
        guard !entry.resourceFork.isEmpty else { return BrowserDownload(name: entry.name, data: entry.dataFork) }
        return BrowserDownload(name: entry.name + ".zip", data: try MacZipArchive.encode([entry]))
    }

    /// Everything in `folder`, or `nil` when it is empty. A single item gives the download its name.
    static func contents(of folder: URL) throws -> BrowserDownload? {
        let names = try visibleNames(in: folder)
        guard let first = names.first else { return nil }
        let only = folder.appendingPathComponent(first)
        if names.count == 1, !isFolder(only) { return try file(only) }

        var archive = Data()
        var writer = MacZipWriter { archive.append($0) }
        for name in names {
            try append(folder.appendingPathComponent(name), path: [name], to: &writer)
        }
        try writer.finish()
        return BrowserDownload(name: (names.count == 1 ? first : "AfterTalk Files") + ".zip", data: archive)
    }

    private static func append(_ item: URL, path: [String], to writer: inout MacZipWriter) throws {
        try writer.append(entry(for: item, path: path))
        guard isFolder(item) else { return }
        for name in try visibleNames(in: item) {
            try append(item.appendingPathComponent(name), path: path + [name], to: &writer)
        }
    }

    /// Everything but the AppleDouble files. A folder may have such a name too.
    private static func visibleNames(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { !$0.hasPrefix("._") || isFolder(folder.appendingPathComponent($0)) }
            .sorted()
    }

    private static func isFolder(_ item: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return unsafe FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private static func entry(for item: URL, path: [String]) throws -> MacZipEntry {
        let sidecar = (try? Data(contentsOf: DiskImageSession.appleDoubleURL(for: item))).flatMap(AppleDouble.parse)
        let attributes = try? FileManager.default.attributesOfItem(atPath: item.path)
        let isFolder = isFolder(item)
        return MacZipEntry(
            pathComponents: path,
            isDirectory: isFolder,
            dataFork: isFolder ? Data() : try Data(contentsOf: item),
            resourceFork: sidecar?.resourceFork ?? Data(),
            finderInfo: sidecar?.finderInfo.map { FinderInfo(data: $0) },
            creationDate: sidecar?.dates?.creationDate ?? attributes?[.creationDate] as? Date,
            modificationDate: attributes?[.modificationDate] as? Date
        )
    }
}

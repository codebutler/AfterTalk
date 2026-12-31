// BrowserSafety.swift
// AfterTalkGUI
//
// Pure helpers for Finder windows: overflow-safe fork totals, stored window geometry, multi-folder
// selections, and collision-free names. No SwiftImGui, AFP client, or platform dependencies, so
// every rule here can be unit-tested on its own.

import Foundation
import AFPProtocol
import Utilities

/// Byte counts reported by a server are untrusted: a bad reply can carry fork lengths whose sum
/// does not fit in 64 bits. These helpers saturate instead of trapping.
enum ForkLengths {
    /// Sum of two byte counts, treating negative values as zero and saturating at `Int64.max`.
    static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = max(0, a).addingReportingOverflow(max(0, b))
        return overflow ? .max : value
    }

    /// Saturating total of both forks of every item.
    static func total(of items: [AFPFileInfo]) -> Int64 {
        items.reduce(Int64(0)) { sum($0, $1.totalForkLength) }
    }

    /// Initial buffer reservation for a fork of `length` bytes. The length is only a server's claim,
    /// so at most 1 MB is reserved up front and the buffer grows as bytes really arrive.
    static func initialCapacity(for length: Int64) -> Int {
        Int(min(max(0, length), 1024 * 1024))
    }
}

extension AFPFileInfo {
    /// Data fork plus resource fork length, saturating on nonsensical server replies.
    var totalForkLength: Int64 { ForkLengths.sum(dataForkLength, resourceForkLength) }
}

/// Window bounds saved in a folder's `DInfo.frRect` (*Inside Macintosh: Macintosh Toolbox
/// Essentials*, Finder Interface, "DInfo"). The QuickDraw `Rect` holds four signed 16-bit
/// coordinates, so a corrupt rectangle's width can exceed `Int16.max`.
enum StoredWindowGeometry {
    typealias Rect = (top: Int16, left: Int16, bottom: Int16, right: Int16)

    /// Largest usable width or height; anything bigger is a damaged record.
    static let maximumExtent = 4096

    /// Width and height of `rect`, or `nil` when it is empty or inverted.
    static func size(of rect: Rect) -> (width: Int, height: Int)? {
        let width = Int(rect.right) - Int(rect.left)
        let height = Int(rect.bottom) - Int(rect.top)
        guard width > 0, height > 0 else { return nil }
        return (min(width, maximumExtent), min(height, maximumExtent))
    }
}

/// Helpers for a List View selection that spans several expanded folders.
enum SelectionScope {
    /// Drop every item that sits inside another selected folder, so acting on the folder does not
    /// also act on its already-moved, already-copied, or already-deleted contents.
    /// - Parameter parents: node ID to parent directory ID for every visible row.
    static func topLevel(_ items: [AFPFileInfo], parents: [UInt32: UInt32]) -> [AFPFileInfo] {
        let selectedFolders = Set(items.filter(\.isDirectory).map(\.nodeID))
        guard !selectedFolders.isEmpty else { return items }
        return items.filter { item in
            var current = parents[item.nodeID] ?? item.parentDirectoryID
            var visited: Set<UInt32> = [item.nodeID]
            while visited.insert(current).inserted {
                if selectedFolders.contains(current) { return false }
                guard let next = parents[current] else { return true }
                current = next
            }
            return true
        }
    }
}

/// Names for files created on an AFP volume.
///
/// AFP 2.x long names are at most 31 MacRoman bytes (*Inside AppleTalk, 2nd Ed.*, Ch. 13, "Catalog
/// node names"); AFP 3.x servers accept Unicode names of up to 255 UTF-16 units.
enum RemoteNaming {
    /// Length of `name` in the unit the server limits.
    static func length(_ name: String, longNames: Bool) -> Int {
        longNames ? name.utf16.count : MacRomanCodec.encodeWithReplacement(name).count
    }

    /// `base` followed by `suffix`, shortening `base` until the result fits the server's limit.
    static func fitting(_ base: String, suffix: String = "", longNames: Bool) -> String {
        let limit = (longNames ? 255 : 31) - length(suffix, longNames: longNames)
        var stem = base
        while stem.count > 1, length(stem, longNames: longNames) > limit { stem.removeLast() }
        return stem + suffix
    }

    /// Collision-free name for a file coming from the local computer. The characters AFP and the
    /// Finder cannot store are replaced.
    static func unique(base: String, used: inout Set<String>, longNames: Bool = false) -> String {
        let clean = MacRomanCodec.sanitizeFilename(base, forHFSPlus: longNames)
        return firstFree(used: &used, longNames: longNames) { n in
            fitting(clean, suffix: n == 1 ? "" : " \(n)", longNames: longNames)
        }
    }

    /// Finder-style duplicate name: "Name copy", "Name copy 2", ...
    static func copyName(base: String, used: inout Set<String>, longNames: Bool = false) -> String {
        firstFree(used: &used, longNames: longNames) { n in
            fitting(base, suffix: n == 1 ? " copy" : " copy \(n)", longNames: longNames)
        }
    }

    /// Name for an item copied between servers: unchanged when it fits and is free.
    static func transferName(base: String, used: inout Set<String>, longNames: Bool) -> String {
        firstFree(used: &used, longNames: longNames) { n in
            fitting(base, suffix: n == 1 ? "" : " \(n)", longNames: longNames)
        }
    }

    /// First candidate not in `used` (compared without case, like HFS), which is then recorded.
    private static func firstFree(
        used: inout Set<String>, longNames: Bool, candidate: (Int) -> String
    ) -> String {
        // `used` is finite, and every candidate differs by its number, so this always ends.
        var n = 1
        while true {
            let name = candidate(n)
            if used.insert(name.lowercased()).inserted { return name }
            n += 1
        }
    }
}

/// Names for files created on this computer.
enum LocalNaming {
    /// `name`, or "stem 2.ext", "stem 3.ext", ... when `exists` reports that the name is taken.
    static func uniqueName(for name: String, exists: (String) -> Bool) -> String {
        guard exists(name) else { return name }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            if !exists(candidate) { return candidate }
            n += 1
        }
    }

    /// The path of a new item in the archive folder `folder`, numbered when another item already has it.
    /// Items selected in different folders can share a name, and Macs compare names without case.
    static func uniquePath(for name: String, in folder: [String], taken: inout Set<String>) -> [String] {
        func key(_ name: String) -> String { (folder + [name]).joined(separator: "/").lowercased() }
        let free = uniqueName(for: name) { taken.contains(key($0)) }
        taken.insert(key(free))
        return folder + [free]
    }

    /// `uniqueName(for:exists:)` against the contents of `directory`, broken links included.
    ///
    /// Pass `withMetadata` when the caller then stores Mac metadata with the file. Off macOS that
    /// writes an AppleDouble companion (`._<name>`, RFC 1740 Appendix B), so a name whose companion
    /// exists is taken too. A plain copy must not ask for this: a companion copied just before its
    /// main file would push that file to another name.
    static func uniqueName(for name: String, in directory: URL, withMetadata: Bool = false) -> String {
        func exists(_ url: URL) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
                || FileManager.default.fileExists(atPath: url.path)
        }
        return uniqueName(for: name) { candidate in
            let url = directory.appendingPathComponent(candidate)
            #if os(macOS)
            return exists(url)
            #else
            return exists(url) || (withMetadata && exists(DiskImageSession.appleDoubleURL(for: url)))
            #endif
        }
    }

    /// Copies `files` into `directory`, each under a free name.
    ///
    /// A file and its AppleDouble companion (`._<name>`, RFC 1740 Appendix B) are copied as a pair
    /// with one new name. A name whose companion exists is taken as well, or the leftover companion
    /// would give the new file the icon and resource fork of another one.
    static func copyFiles(_ files: [URL], into directory: URL) throws {
        let dropped = Set(files.map(\.standardizedFileURL.path))
        func isPresent(_ url: URL) -> Bool {
            (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
        }
        for file in files {
            let name = file.lastPathComponent
            let folder = file.deletingLastPathComponent()
            if name.hasPrefix("._"), name.count > 2 {
                let main = folder.appendingPathComponent(String(name.dropFirst(2)))
                // Copied together with its main file.
                if dropped.contains(main.standardizedFileURL.path) { continue }
            }
            let newName = uniqueName(for: name) { candidate in
                isPresent(directory.appendingPathComponent(candidate))
                    || isPresent(directory.appendingPathComponent("._" + candidate))
            }
            try FileManager.default.copyItem(at: file, to: directory.appendingPathComponent(newName))
            let companion = folder.appendingPathComponent("._" + name)
            #if os(macOS)
            // macOS copies the metadata itself; only a companion that was dropped too is a file.
            let hasCompanion = dropped.contains(companion.standardizedFileURL.path) && isPresent(companion)
            #else
            let hasCompanion = isPresent(companion)
            #endif
            if hasCompanion {
                try FileManager.default.copyItem(at: companion, to: directory.appendingPathComponent("._" + newName))
            }
        }
    }
}

/// Account checks made before AppleShare or dial-in starts accepting connections.
enum SharingAccounts {
    /// Name of the first registered account that has no password, or `nil` when all are complete.
    /// Starting with one would let anybody who knows the name sign in with an empty password.
    static func firstMissingPassword(_ accounts: [(name: String, password: String)]) -> String? {
        for account in accounts where account.password.isEmpty {
            let name = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return nil
    }

    /// Message shown when a service refuses to start.
    static func missingPasswordMessage(account: String, service: String) -> String {
        "Enter a password for \"\(account)\" before starting \(service)."
    }
}

/// Private temporary copy of an item dragged out of a server or disk image window.
enum StagedItem {
    /// Start of the name of the folder made for each copy.
    static let folderPrefix = "aftertalk-drop-"

    /// Remove a staged file together with its folder. Any other file is left alone.
    static func remove(at url: URL) {
        let folder = url.deletingLastPathComponent()
        guard folder.lastPathComponent.hasPrefix(folderPrefix) else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}

// AFPDesktopDatabase.swift
// AFPServer
//
// Storage behind the AFP Desktop database calls (Inside AppleTalk 13-37):
// icons by (creator, type, icon type), APPL mappings by creator, and Finder
// comments by catalog node. A volume may supply its own storage; a volume
// that does not (or whose storage declines a call) uses a bounded in-memory
// database the server keeps per volume for as long as it runs.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// An icon kept in the Desktop database.
public struct AFPDesktopIcon: Sendable, Equatable {
    public var tag: UInt32
    public var bitmap: Data

    public init(tag: UInt32, bitmap: Data) {
        self.tag = tag
        self.bitmap = bitmap
    }
}

/// What FPGetIconInfo returns for one of a creator's icons.
public struct AFPDesktopIconInfo: Sendable, Equatable {
    public var tag: UInt32
    public var fileType: UInt32
    public var iconType: UInt8
    public var size: UInt16

    public init(tag: UInt32, fileType: UInt32, iconType: UInt8, size: UInt16) {
        self.tag = tag
        self.fileType = fileType
        self.iconType = iconType
        self.size = size
    }
}

/// An APPL mapping: where an application with a given creator lives.
public struct AFPApplMapping: Sendable, Equatable {
    /// The application's parent directory.
    public var directoryID: UInt32
    /// The application's name in that directory.
    public var name: String
    public var tag: UInt32

    public init(directoryID: UInt32, name: String, tag: UInt32) {
        self.directoryID = directoryID
        self.name = name
        self.tag = tag
    }
}

/// Desktop database storage. A method that throws `AFPVolumeError` with
/// `callNotSupported` declines: the server then uses its in-memory
/// database for that call. Indexes are 1-based.
public protocol AFPDesktopDatabase: Sendable {
    /// The icon, or nil if there is none.
    func icon(creator: UInt32, fileType: UInt32, iconType: UInt8) async throws -> AFPDesktopIcon?
    /// The `index`th icon of `creator` (1-based), or nil past the end.
    func iconInfo(creator: UInt32, index: UInt16) async throws -> AFPDesktopIconInfo?
    /// Add or replace an icon. Replacing one of a different size throws
    /// `iconTypeErr` (FPAddIcon).
    func addIcon(creator: UInt32, fileType: UInt32, iconType: UInt8, icon: AFPDesktopIcon) async throws
    /// Add or replace the mapping for the same creator, directory and name.
    func addAPPL(creator: UInt32, mapping: AFPApplMapping) async throws
    /// Remove a mapping; false if there was none.
    func removeAPPL(creator: UInt32, directoryID: UInt32, name: String) async throws -> Bool
    /// The `index`th mapping of `creator` (1-based), or nil past the end.
    func appl(creator: UInt32, index: UInt16) async throws -> AFPApplMapping?
    /// The comment of a file or directory, or nil if it has none.
    func comment(nodeID: UInt32) async throws -> Data?
    /// Set (non-nil) or remove (nil) a comment; returns whether one existed.
    @discardableResult
    func setComment(nodeID: UInt32, comment: Data?) async throws -> Bool
}

/// The in-memory Desktop database: what a volume without storage of its own
/// keeps while the server runs. Bounded, since every entry comes from the
/// network.
public actor InMemoryDesktopDatabase: AFPDesktopDatabase {
    public struct Limits: Sendable {
        public var maxIcons = 2048
        public var maxIconBytes = 2 * 1024 * 1024
        public var maxAppls = 1024
        public var maxComments = 4096
        public init() {}
    }

    struct IconKey: Hashable {
        let creator: UInt32
        let fileType: UInt32
        let iconType: UInt8
    }

    private let limits: Limits
    private var icons: [IconKey: AFPDesktopIcon] = [:]
    /// Each creator's icons in the order they were first added (stable
    /// FPGetIconInfo indexes).
    private var iconOrder: [UInt32: [IconKey]] = [:]
    private var iconBytes = 0
    private var appls: [UInt32: [AFPApplMapping]] = [:]
    private var applCount = 0
    private var comments: [UInt32: Data] = [:]

    public init(limits: Limits = Limits()) {
        self.limits = limits
    }

    public func icon(creator: UInt32, fileType: UInt32, iconType: UInt8) -> AFPDesktopIcon? {
        icons[IconKey(creator: creator, fileType: fileType, iconType: iconType)]
    }

    public func iconInfo(creator: UInt32, index: UInt16) -> AFPDesktopIconInfo? {
        guard index >= 1, let keys = iconOrder[creator], Int(index) <= keys.count else { return nil }
        let key = keys[Int(index) - 1]
        guard let icon = icons[key] else { return nil }
        return AFPDesktopIconInfo(tag: icon.tag, fileType: key.fileType, iconType: key.iconType, size: UInt16(clamping: icon.bitmap.count))
    }

    public func addIcon(creator: UInt32, fileType: UInt32, iconType: UInt8, icon: AFPDesktopIcon) throws {
        let key = IconKey(creator: creator, fileType: fileType, iconType: iconType)
        if let existing = icons[key] {
            guard existing.bitmap.count == icon.bitmap.count else { throw AFPVolumeError(.iconTypeErr) }
            icons[key] = icon
            return
        }
        guard icons.count < limits.maxIcons, iconBytes + icon.bitmap.count <= limits.maxIconBytes else {
            throw AFPVolumeError(.diskFull, "desktop database full")
        }
        icons[key] = icon
        iconBytes += icon.bitmap.count
        iconOrder[creator, default: []].append(key)
    }

    public func addAPPL(creator: UInt32, mapping: AFPApplMapping) throws {
        var list = appls[creator] ?? []
        // Compare application names with authentic ASIP 6.2.0 MacRoman FastRelString (s1[0x2904c])
        if let index = list.firstIndex(where: {
            $0.directoryID == mapping.directoryID && MacRomanFastRelString.equal($0.name, mapping.name)
        }) {
            list[index] = mapping
        } else {
            guard applCount < limits.maxAppls else { throw AFPVolumeError(.diskFull, "desktop database full") }
            list.append(mapping)
            applCount += 1
        }
        appls[creator] = list
    }

    public func removeAPPL(creator: UInt32, directoryID: UInt32, name: String) -> Bool {
        guard var list = appls[creator],
              let index = list.firstIndex(where: {
                  $0.directoryID == directoryID && MacRomanFastRelString.equal($0.name, name)
              }) else { return false }
        list.remove(at: index)
        applCount -= 1
        appls[creator] = list.isEmpty ? nil : list
        return true
    }

    public func appl(creator: UInt32, index: UInt16) -> AFPApplMapping? {
        guard index >= 1, let list = appls[creator], Int(index) <= list.count else { return nil }
        return list[Int(index) - 1]
    }

    public func comment(nodeID: UInt32) -> Data? {
        comments[nodeID]
    }

    @discardableResult
    public func setComment(nodeID: UInt32, comment: Data?) throws -> Bool {
        let existed = comments[nodeID] != nil
        if let comment {
            guard existed || comments.count < limits.maxComments else { throw AFPVolumeError(.diskFull, "desktop database full") }
            comments[nodeID] = comment.prefix(AFPDesktopLimits.maxCommentLength)
        } else {
            comments[nodeID] = nil
        }
        return existed
    }
}

public enum AFPDesktopLimits {
    /// "If the comment length is greater than 199 bytes, the comment will
    /// be truncated to 199 bytes" (FPAddComment, *Inside AppleTalk* p. 13-53).
    public static let maxCommentLength = 199
    /// Largest icon bitmap `FPAddIcon` accepts: `1024` (`0x400`) bytes (`icl8`, 32×32 8-bit).
    ///
    /// Verified directly from AppleShare IP 6.2.0 (`AddIcon @ 10079a28`): enforces
    /// `size <= 1024` (else `kFPParamErr -5019`) and `size >= 1` (else `kFPIconTypeErr -5030`).
    public static let maxIconBytes = 1024
}

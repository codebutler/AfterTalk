// LobbyFile.swift
// AfterTalkChat
//
// Files that two linked computers send each other (docs/P2P_PROTOCOL.md section 11.9).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// What someone hears about a file before they take it. The file itself goes over the direct link afterwards.
public struct LobbyFile: Sendable, Hashable, Codable {
    /// Without a folder.
    public let name: String
    /// Of the data fork.
    public let size: Int64
    /// Of the resource fork.
    public let resourceSize: Int64
    public let type: UInt32
    public let creator: UInt32
    /// The Finder flags that say something about the file and not about the disk it is on.
    public let flags: UInt16
    public let created: Date?
    public let modified: Date?
    /// SHA-256 of both forks, the data fork first.
    public let digest: Data

    /// Has a bundle, is an alias, is a stationery pad, has an icon of its own (*Macintosh Toolbox Essentials*,
    /// chapter 7). Above all not "invisible".
    static let keptFlags: UInt16 = 0xAC00
    public static let maxSize: Int64 = 1 << 40
    /// The Resource Manager reads no more, as its offsets have 24 bits (*More Macintosh Toolbox*, chapter 1).
    public static let maxResourceSize: Int64 = 16 << 20

    public init(
        name: String, size: Int64, resourceSize: Int64, type: UInt32 = 0, creator: UInt32 = 0, flags: UInt16 = 0,
        created: Date? = nil, modified: Date? = nil, digest: Data
    ) {
        (self.name, self.size, self.resourceSize, self.type, self.creator) = (name, size, resourceSize, type, creator)
        (self.flags, self.created, self.modified, self.digest) = (flags & Self.keptFlags, created, modified, digest)
    }

    /// Of everything that is sent.
    public var total: Int64 { size + resourceSize }

    /// What another computer said, if it makes sense, with a name that is safe to use and to show.
    var cleaned: Self? {
        guard (0...Self.maxSize).contains(size), (0...Self.maxResourceSize).contains(resourceSize), digest.count == 32,
              let name = Self.safeName(name) else { return nil }
        return Self(
            name: name, size: size, resourceSize: resourceSize, type: type, creator: creator, flags: flags,
            created: created, modified: modified, digest: digest
        )
    }

    /// One that stays in its folder, isn't hidden, and is short enough for every disk together with a number.
    public static func safeName(_ name: String) -> String? {
        guard var name = LobbyText.visible(name)?.replacingScalars({ $0 == "/" ? ":" : $0 == "\\" ? "-" : $0 }) else { return nil }
        if name.hasPrefix(".") { name = "_" + name.dropFirst() }
        guard name.utf8.count > 200 else { return name }
        // The end says what kind of file it is.
        let dot = name.lastIndex(of: ".").map { name[$0...] }
        let ending = dot.map { $0.utf8.count <= 20 ? String($0) : "" } ?? ""
        var start = name.dropLast(ending.count)
        while start.utf8.count + ending.utf8.count > 200 { start.removeLast() }
        return start.isEmpty ? nil : start + ending
    }
}

/// How far a file is that was offered.
public struct LobbyTransfer: Sendable, Hashable, Codable {
    /// How far it got.
    public enum Step: String, Sendable, Codable {
        /// The recipient has not answered yet.
        case offered
        /// Taken, and maybe already on its way. It goes on whenever the two computers are connected.
        case accepted
        case ended
        case arrived
    }

    /// Why it ended.
    public enum Reason: String, Sendable, Codable {
        /// By the recipient, before it began.
        case declined
        /// By the recipient, on its way. The offer still stands.
        case stopped
        /// By the sender.
        case withdrawn
        /// The sender's file is not there any more, or it is another one now.
        case gone
        /// The recipient could not write it.
        case notSaved
    }

    public let step: Step
    public let reason: Reason?
    /// At the sender the file, at the recipient where it is being written, and in the end where it is.
    public let path: String?
    /// The last change counts, whichever program made it.
    let date: Date

    public init(_ step: Step, because reason: Reason? = nil, path: String? = nil, date: Date = Date()) {
        (self.step, self.reason, self.path, self.date) = (step, reason, path, date)
    }
}

// AFPClient+Move.swift
// AFPProtocol
//
// Moving an item over one that already exists, for the mounts (Linux FUSE and the macOS Finder extension).

import Logging

/// An item on an AFP volume: the directory that holds it and its name there.
public struct AFPItemPlace: Sendable, Equatable {
    public var directoryID: UInt32
    public var name: String

    public init(directoryID: UInt32, name: String) {
        self.directoryID = directoryID
        self.name = name
    }
}

/// Moves items within one AFP volume, also over an item that is already there.
///
/// AFP has no rename that replaces: FPRename and FPMoveAndRename fail with ObjectExists
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 13). POSIX `rename` must replace, and the old file must not be lost
/// if something goes wrong on the way.
///
/// The steps are separate AFP commands, so run a whole move inside the mount's own reconnect wrapper, with the
/// policy that a change is not repeated.
public struct AFPItemMover {
    private let client: AFPClient
    private let volumeID: () -> UInt16
    private static let logger = Logger(label: "com.codebutler.aftertalk.afp.move")

    /// - Parameter volumeID: Asked before every command, because a reconnect in the middle of a move, caused by
    ///   another request, gives the volume a new ID.
    public init(client: AFPClient, volumeID: @escaping () -> UInt16) {
        self.client = client
        self.volumeID = volumeID
    }

    /// Renames or moves an item to a place that is free.
    public func move(
        _ source: AFPItemPlace, to target: AFPItemPlace, isolation: isolated (any Actor)? = #isolation
    ) async throws {
        if source.directoryID == target.directoryID {
            try await client.rename(
                volumeID: volumeID(), directoryID: source.directoryID, oldPath: source.name, newName: target.name
            )
        } else {
            try await client.moveAndRename(
                volumeID: volumeID(), sourceDirectoryID: source.directoryID, destDirectoryID: target.directoryID,
                sourcePath: source.name, newName: target.name
            )
        }
    }

    /// Moves `source` to `target`, where the item `existingName` is now.
    ///
    /// - Parameter existingName: The name of the old item. It can differ from `target.name` in case only.
    public func move(
        _ source: AFPItemPlace, to target: AFPItemPlace, replacing existingName: String, isDirectory: Bool,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        if isDirectory {
            // FPDelete refuses a folder that is not empty, as `rename` must, so deleting it first loses nothing.
            try await client.delete(volumeID: volumeID(), directoryID: target.directoryID, path: existingName)
            try await move(source, to: target)
        } else {
            try await move(source, to: target, replacingFile: existingName)
        }
    }

    /// The old file gets a temporary name first and is deleted last. If a step fails, it gets its name back.
    private func move(
        _ source: AFPItemPlace, to target: AFPItemPlace, replacingFile existingName: String,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        let existing = AFPItemPlace(directoryID: target.directoryID, name: existingName)
        // Short enough for the 31 characters that AFP 2.x allows.
        let aside = AFPItemPlace(directoryID: target.directoryID, name: "AfterTalk-\(UInt32.random(in: 0...UInt32.max)).tmp")
        try await move(existing, to: aside)
        do {
            try await move(source, to: target)
            do {
                try await client.delete(volumeID: volumeID(), directoryID: aside.directoryID, path: aside.name)
            } catch {
                // For example, the old file is open on another computer.
                try await move(target, to: source)
                throw error
            }
        } catch {
            do {
                try await move(aside, to: existing)
            } catch {
                Self.logger.error("Could not restore '\(existingName)'. The old file is now '\(aside.name)' in the same folder.")
            }
            throw error
        }
    }
}

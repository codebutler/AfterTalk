// AFPByteRangeLockTable.swift
// AFPServer
//
// Which forks are open, how, and which of their bytes are locked, for all sessions.

import AFPProtocol
import Utilities

/// Server-wide fork synchronization: the access and deny modes of every open fork
/// (`FPOpenFork`, p. 13-36) and the byte-range locks of `FPByteRangeLock` (`0x01`).
///
/// Implements the AFP byte-range locking model specified in *Inside AppleTalk, Second Edition*
/// (1990), Chapter 13, `FPByteRangeLock`, pp. 13-55 to 13-57:
/// - Lock ownership is scoped by `(sessionID, forkRef)` (`OForkRefNum`) — two opens of the same
///   fork act as independent owners even within the same session.
/// - Overlapping locks by the **same** `(sessionID, forkRef)` fail with `kFPRangeOverlap` (`-5021`).
/// - Overlapping locks by **another** `(sessionID, forkRef)` fail with `kFPLockErr` (`-5013`).
/// - Unlocking requires an exact `(start, length)` match held by that `(sessionID, forkRef)`
///   (partial unlocks are disallowed and return `kFPRangeNotLocked`, `-5020`).
/// - `FPCloseFork` and session teardown automatically release all locks held by the fork/session.
///
/// Required by Classic Mac OS 8.x/9 Finder when moving items to `Network Trash Folder`:
/// Finder opens `Network Trash Folder/Trash Can Usage Map` and probes byte offsets via
/// `FPByteRangeLock` (`0x01`) to claim a unique `Trash Can #N` slot; returning `-5024`
/// (`kFPCallNotSupported`) causes Mac OS 8.1 Finder to spin indefinitely.
final class AFPByteRangeLockTable: @unchecked Sendable {
    /// Canonical key identifying a single fork across all sessions on the server.
    struct ForkKey: Hashable, Sendable {
        let volumeID: UInt16
        let directoryID: UInt32
        let foldedPath: [UInt8]
        let isResourceFork: Bool

        /// Direct member-wise key.
        init(volumeID: UInt16, directoryID: UInt32, foldedPath: [UInt8], isResourceFork: Bool) {
            self.volumeID = volumeID
            self.directoryID = directoryID
            self.foldedPath = foldedPath
            self.isResourceFork = isResourceFork
        }

        /// Key for one fork of the file `item`, by its node ID so that it survives a rename or
        /// move while the fork is open and every session gets the same key whatever spelling of
        /// the name it used. (`directoryID` then holds the file's own ID and `foldedPath` is
        /// empty.) A volume that reports no node ID is keyed by parent directory and name.
        init(volumeID: UInt16, item: ServerFileInfo, isResourceFork: Bool, encoding: MacScriptEncoding) {
            self.init(
                volumeID: volumeID,
                directoryID: item.nodeID != 0 ? item.nodeID : item.parentDirectoryID,
                foldedPath: item.nodeID != 0 ? [] : encoding.foldKey(item.name),
                isResourceFork: isResourceFork
            )
        }
    }

    /// One successful `FPOpenFork`: who holds it, and the access and deny modes it contributes
    /// to the fork's cumulative modes (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-36).
    private struct OpenEntry: Sendable {
        let sessionID: UInt32
        let forkRef: UInt16
        /// Bit 0 read, bit 1 write (AccessMode bits 0-1, p. 13-117).
        let access: UInt16
        /// Bit 0 deny read, bit 1 deny write (AccessMode bits 4-5, p. 13-117).
        let deny: UInt16
    }

    /// A single locked byte range `[start, endInclusive]` held by one open fork reference.
    /// Uses closed-interval `endInclusive` with saturating addition so 64-bit `FPByteRangeLockExt`
    /// locks extending through `Int64.max` (`length == -1`) never overflow `Int64`.
    private struct LockEntry: Sendable {
        let sessionID: UInt32
        let forkRef: UInt16
        let start: Int64
        let length: Int64
        let endInclusive: Int64

        init(sessionID: UInt32, forkRef: UInt16, start: Int64, length: Int64) {
            self.sessionID = sessionID
            self.forkRef = forkRef
            self.start = start
            self.length = length
            let (end, overflow) = start.addingReportingOverflow(length - 1)
            self.endInclusive = overflow ? Int64.max : end
        }
    }

    /// Maximum total locks permitted server-wide before returning `kFPNoMoreLocks` (`-5015`).
    static let maxLocks = 4096

    /// Maximum byte-range locks a single session may hold, so no one session can exhaust the
    /// server-wide table and starve the others.
    static let maxLocksPerSession = 1024

    private let lock = PlatformLock()
    private var entriesByFork: [ForkKey: [LockEntry]] = [:]
    private var totalLocks = 0
    private var opensByFork: [ForkKey: [OpenEntry]] = [:]

    /// Record an open of `forkKey` with the AFP `accessMode`, unless it conflicts with an open
    /// already in place; returns `false` (`kFPDenyConflict`, `-5006`) on a conflict.
    ///
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-36 to 13-37, Table 13-1: the open succeeds only
    /// if the requested access is denied by no current open (cumulative deny mode) and the
    /// requested deny mode excludes no current access (cumulative access mode). Every open
    /// access path counts, the caller's own included (p. 13-118: the file's parameters come back
    /// with a conflict so the user can tell whether they are the one who has the fork open).
    func open(forkKey: ForkKey, sessionID: UInt32, forkRef: UInt16, accessMode: UInt16) -> Bool {
        let access = accessMode & 0x3
        let deny = (accessMode >> 4) & 0x3
        return lock.withLock {
            for entry in opensByFork[forkKey] ?? [] where access & entry.deny != 0 || deny & entry.access != 0 {
                return false
            }
            opensByFork[forkKey, default: []].append(
                OpenEntry(sessionID: sessionID, forkRef: forkRef, access: access, deny: deny)
            )
            return true
        }
    }

    /// Whether any session has either fork of `item` open (`kFPFileBusy`, `-5010`, from
    /// `FPDelete` p. 13-71 and a hard `FPCreateFile` p. 13-69: "open by any user").
    func isOpen(volumeID: UInt16, item: ServerFileInfo, encoding: MacScriptEncoding) -> Bool {
        lock.withLock {
            [false, true].contains { resource in
                opensByFork[ForkKey(volumeID: volumeID, item: item, isResourceFork: resource, encoding: encoding)] != nil
            }
        }
    }

    /// Forget the opens `matching` selects. The caller holds `lock`.
    private func removeOpens(matching: (OpenEntry) -> Bool) {
        for (key, entries) in opensByFork {
            let kept = entries.filter { !matching($0) }
            if kept.count != entries.count {
                opensByFork[key] = kept.isEmpty ? nil : kept
            }
        }
    }

    /// Attempt to acquire a byte-range lock `[start, start + length - 1]` on `forkKey`.
    ///
    /// Returns `.noError` on success, `.rangeOverlap` (`-5021`) if the same `(sessionID, forkRef)`
    /// already locks an overlapping byte, `.lockErr` (`-5013`) if another open fork holds an
    /// overlapping byte, or `.noMoreLocks` (`-5015`) if the table cap is reached.
    func acquire(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> AFPResultCode {
        lock.withLock {
            let (rawEnd, overflow) = start.addingReportingOverflow(length - 1)
            let endInclusive = overflow ? Int64.max : rawEnd
            let existing = entriesByFork[forkKey] ?? []
            for entry in existing {
                // Two closed intervals [a, b] and [c, d] overlap iff a <= d && c <= b.
                if start <= entry.endInclusive && entry.start <= endInclusive {
                    if entry.sessionID == sessionID && entry.forkRef == forkRef {
                        return .rangeOverlap
                    }
                    return .lockErr
                }
            }
            guard totalLocks < Self.maxLocks else {
                return .noMoreLocks
            }
            // Per-session cap: without it one logged-in or guest session can take every slot in the
            // server-wide table and make all other sessions fail with kFPNoMoreLocks. Counting this
            // session's current locks across all forks is cheap because the table is small (<= maxLocks).
            var sessionLocks = 0
            for entries in entriesByFork.values {
                for entry in entries where entry.sessionID == sessionID { sessionLocks += 1 }
            }
            guard sessionLocks < Self.maxLocksPerSession else {
                return .noMoreLocks
            }
            entriesByFork[forkKey, default: []].append(
                LockEntry(sessionID: sessionID, forkRef: forkRef, start: start, length: length)
            )
            totalLocks += 1
            return .noError
        }
    }

    /// Release an exact `[start, start + length)` lock previously acquired by `(sessionID, forkRef)`.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 13, p. 13-56, partial unlocks are not allowed; returns
    /// `.rangeNotLocked` (`-5020`) unless an exact `(start, length)` entry owned by `(sessionID, forkRef)`
    /// exists.
    func unlock(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> AFPResultCode {
        lock.withLock {
            guard var list = entriesByFork[forkKey],
                  let idx = list.firstIndex(where: {
                      $0.sessionID == sessionID && $0.forkRef == forkRef
                          && $0.start == start && $0.length == length
                  }) else {
                return .rangeNotLocked
            }
            list.remove(at: idx)
            totalLocks -= 1
            if list.isEmpty {
                entriesByFork.removeValue(forKey: forkKey)
            } else {
                entriesByFork[forkKey] = list
            }
            return .noError
        }
    }

    /// Release a specific open fork: its access and deny modes and all byte-range locks it
    /// holds (`FPCloseFork`, p. 13-56).
    func release(sessionID: UInt32, forkRef: UInt16) {
        lock.withLock {
            removeOpens { $0.sessionID == sessionID && $0.forkRef == forkRef }
            for key in Array(entriesByFork.keys) {
                guard var list = entriesByFork[key] else { continue }
                let before = list.count
                list.removeAll { $0.sessionID == sessionID && $0.forkRef == forkRef }
                totalLocks -= (before - list.count)
                if list.isEmpty {
                    entriesByFork.removeValue(forKey: key)
                } else {
                    entriesByFork[key] = list
                }
            }
        }
    }

    /// Release all opens and byte-range locks held by a closing/disconnected session.
    func release(sessionID: UInt32) {
        lock.withLock {
            removeOpens { $0.sessionID == sessionID }
            for key in Array(entriesByFork.keys) {
                guard var list = entriesByFork[key] else { continue }
                let before = list.count
                list.removeAll { $0.sessionID == sessionID }
                totalLocks -= (before - list.count)
                if list.isEmpty {
                    entriesByFork.removeValue(forKey: key)
                } else {
                    entriesByFork[key] = list
                }
            }
        }
    }

    /// Release all opens and byte-range locks on a removed/unshared volume across all sessions.
    func release(volumeID: UInt16) {
        lock.withLock {
            opensByFork = opensByFork.filter { $0.key.volumeID != volumeID }
            for key in Array(entriesByFork.keys) where key.volumeID == volumeID {
                if let list = entriesByFork.removeValue(forKey: key) {
                    totalLocks -= list.count
                }
            }
        }
    }

    /// Return `true` if another `(sessionID, forkRef)` holds any byte-range lock on `forkKey`
    /// overlapping `[start, start + length - 1]` (used by `FPSetForkParms` truncation checks,
    /// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-141 & Netatalk `FPSetForkParms:test62`).
    func hasConflictingLock(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> Bool {
        firstConflict(forkKey: forkKey, sessionID: sessionID, forkRef: forkRef, start: start, length: length) != nil
    }

    /// The first byte of `[start, start + length - 1]` locked by another `(sessionID, forkRef)`,
    /// or `nil`. `FPRead` returns the bytes before it with `kFPLockErr` (p. 13-124); `FPWrite`
    /// writes nothing if there is one (p. 13-145).
    func firstConflict(
        forkKey: ForkKey,
        sessionID: UInt32,
        forkRef: UInt16,
        start: Int64,
        length: Int64
    ) -> Int64? {
        guard length > 0 else { return nil }
        return lock.withLock {
            let (rawEnd, overflow) = start.addingReportingOverflow(length - 1)
            let endInclusive = overflow ? Int64.max : rawEnd
            var first: Int64?
            for entry in entriesByFork[forkKey] ?? [] {
                if entry.sessionID == sessionID && entry.forkRef == forkRef { continue }
                if start <= entry.endInclusive && entry.start <= endInclusive {
                    first = min(first ?? Int64.max, max(start, entry.start))
                }
            }
            return first
        }
    }
}

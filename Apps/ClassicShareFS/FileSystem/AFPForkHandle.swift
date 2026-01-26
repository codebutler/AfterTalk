// AFPForkHandle.swift
// ClassicShareFS
//
// Handle for an open AFP file fork

import Foundation
import AFPProtocol

/// Handle for an open file fork (data or resource)
/// FSKit uses forkID (UInt64) to track open files, this class stores the associated state
final class AFPForkHandle {
    /// Unique ID for this open fork
    let forkID: UInt64

    /// AFP fork reference number from the server
    let forkRefNum: UInt16

    /// The item this fork belongs to
    let item: AFPItem

    /// Whether this is the resource fork (vs data fork)
    let isResourceFork: Bool

    /// Access mode (read/write)
    let accessMode: ForkAccessMode

    /// Current read/write position (tracked locally)
    var position: Int64 = 0

    init(forkID: UInt64,
         forkRefNum: UInt16,
         item: AFPItem,
         isResourceFork: Bool,
         accessMode: ForkAccessMode) {
        self.forkID = forkID
        self.forkRefNum = forkRefNum
        self.item = item
        self.isResourceFork = isResourceFork
        self.accessMode = accessMode
    }

    /// Fork length
    var length: Int64 {
        return isResourceFork ? item.resourceForkLength : item.dataForkLength
    }

    /// Whether this fork is readable
    var isReadable: Bool {
        return accessMode.contains(.read)
    }

    /// Whether this fork is writable
    var isWritable: Bool {
        return accessMode.contains(.write)
    }
}

// MARK: - CustomStringConvertible

extension AFPForkHandle: CustomStringConvertible {
    var description: String {
        let forkType = isResourceFork ? "rsrc" : "data"
        let mode = isWritable ? "rw" : "ro"
        return "AFPForkHandle(id=\(forkID), ref=\(forkRefNum), \(forkType), \(mode), '\(item.name)')"
    }
}

// NFSFileHandleMap.swift
// NFSServer
//
// Maps NFS file handles to AFP volume/node IDs

import Foundation

/// Manages mapping between NFS file handles and internal identifiers
///
/// File handle format (16 bytes):
/// - [0-1]:  Volume ID (UInt16)
/// - [2-5]:  Node ID (UInt32)
/// - [6-7]:  Generation (UInt16) - incremented when node is deleted/recreated
/// - [8-15]: Reserved for future use
public actor NFSFileHandleMap {
    /// Map from (volumeID, nodeID) to generation counter
    private var generations: [UInt64: UInt16] = [:]

    /// Deleted handles (stale)
    private var staleHandles: Set<UInt64> = []

    public init() {}

    /// Create a file handle for a volume/node pair
    public func createHandle(volumeID: UInt16, nodeID: UInt32) -> NFS3FileHandle {
        let key = makeKey(volumeID: volumeID, nodeID: nodeID)
        let generation = generations[key] ?? 0
        return NFS3FileHandle(volumeID: volumeID, nodeID: nodeID, generation: generation)
    }

    /// Validate a file handle and extract its components
    /// Returns nil if the handle is stale (deleted and recreated)
    public func validateHandle(_ handle: NFS3FileHandle) -> (volumeID: UInt16, nodeID: UInt32)? {
        let volumeID = handle.volumeID
        let nodeID = handle.nodeID
        let handleGen = handle.generation

        let key = makeKey(volumeID: volumeID, nodeID: nodeID)

        // Check if handle is stale
        if staleHandles.contains(key) {
            return nil
        }

        // Check generation
        let currentGen = generations[key] ?? 0
        if handleGen != currentGen {
            return nil
        }

        return (volumeID, nodeID)
    }

    /// Mark a node as deleted (invalidates existing handles)
    public func invalidateNode(volumeID: UInt16, nodeID: UInt32) {
        let key = makeKey(volumeID: volumeID, nodeID: nodeID)

        // Increment generation so old handles become stale
        let currentGen = generations[key] ?? 0
        generations[key] = currentGen &+ 1

        // Mark as stale temporarily
        staleHandles.insert(key)
    }

    /// Clear stale status for a node (after recreation)
    public func clearStale(volumeID: UInt16, nodeID: UInt32) {
        let key = makeKey(volumeID: volumeID, nodeID: nodeID)
        staleHandles.remove(key)
    }

    /// Create a root handle for a volume (node ID = 2, the AFP root directory)
    public func createRootHandle(volumeID: UInt16) -> NFS3FileHandle {
        return createHandle(volumeID: volumeID, nodeID: 2)  // AFP root dir is always nodeID 2
    }

    /// Check if a handle refers to the root directory
    public func isRootHandle(_ handle: NFS3FileHandle) -> Bool {
        return handle.nodeID == 2
    }

    // MARK: - Private

    private func makeKey(volumeID: UInt16, nodeID: UInt32) -> UInt64 {
        return UInt64(volumeID) << 32 | UInt64(nodeID)
    }
}

// MARK: - Handle Utilities

extension NFS3FileHandle {
    /// Check if this is a valid-looking handle (basic sanity check)
    public var isValid: Bool {
        return data.count >= 8 && volumeID > 0
    }

    /// Debug description
    public var debugDescription: String {
        return "NFS3FileHandle(vol=\(volumeID), node=\(nodeID), gen=\(generation))"
    }
}

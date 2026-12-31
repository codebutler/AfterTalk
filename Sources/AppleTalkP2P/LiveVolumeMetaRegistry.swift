// LiveVolumeMetaRegistry.swift
// AppleTalkP2P
//
// The names and peer audiences of the shared folders, for the file servers of the desktop app and the daemon.

public import AFPServer
#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Thread-safe live metadata table backing ``P2PManager/makeAFPAccessResolver(shareNameForVolumeID:)`` so live
/// shared-folder adds, removes, renames, read-only toggles, and P2P audience edits take
/// effect immediately for connected P2P peers without restarting `AFPServerCore`.
public final class LiveVolumeMetaRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)] = [:]

    public init() {}

    public func reset(_ map: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)]) {
        lock.lock()
        entries = map
        lock.unlock()
    }

    public func set(volumeID: UInt16, name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool) {
        lock.lock()
        entries[volumeID] = (name, defaultAudience, isReadOnly)
        lock.unlock()
    }

    public func remove(volumeID: UInt16) {
        lock.lock()
        entries.removeValue(forKey: volumeID)
        lock.unlock()
    }

    public func lookup(volumeID: UInt16) -> (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        return entries[volumeID]
    }
}

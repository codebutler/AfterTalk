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

    private var lastRefresh = 0, appliedRefresh = 0

    public init() {}

    public func reset(_ map: [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)]) {
        lock.lock()
        entries = map
        lock.unlock()
    }

    /// Replaces everything by what `read` returns, unless a refresh that began later is done already. That
    /// one has read every change that this one was called for, and this one may have read less.
    public func refresh(
        from read: () async -> [UInt16: (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)]
    ) async {
        let number = lock.withLock {
            lastRefresh += 1
            return lastRefresh
        }
        let map = await read()
        lock.withLock {
            guard number > appliedRefresh else { return }
            appliedRefresh = number
            entries = map
        }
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

// LiveVolumeMetaRegistry.swift
// AppleTalkP2P
//
// The names and peer audiences of the shared folders, for the file servers of the desktop app and the daemon.

public import AFPServer
import Utilities

/// Thread-safe live metadata table backing ``P2PManager/makeAFPAccessResolver(shareNameForVolumeID:)`` so live
/// shared-folder adds, removes, renames, read-only toggles, and P2P audience edits take
/// effect immediately for connected P2P peers without restarting `AFPServerCore`.
public final class LiveVolumeMetaRegistry: Sendable {
    public typealias Entry = (name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool)

    private struct State {
        var entries: [UInt16: Entry] = [:]
        var lastRefresh = 0, appliedRefresh = 0
    }

    private let state = Locked(State())

    public init() {}

    public func reset(_ map: [UInt16: Entry]) {
        state.withLock { $0.entries = map }
    }

    /// Replaces everything by what `read` returns, unless a refresh that began later is done already. That
    /// one has read every change that this one was called for, and this one may have read less.
    public func refresh(from read: () async -> [UInt16: Entry]) async {
        let number = state.withLock { state in
            state.lastRefresh += 1
            return state.lastRefresh
        }
        let map = await read()
        state.withLock { state in
            guard number > state.appliedRefresh else { return }
            state.appliedRefresh = number
            state.entries = map
        }
    }

    public func set(volumeID: UInt16, name: String, defaultAudience: AFPP2PAudience, isReadOnly: Bool) {
        state.withLock { $0.entries[volumeID] = (name, defaultAudience, isReadOnly) }
    }

    public func remove(volumeID: UInt16) {
        state.withLock { $0.entries[volumeID] = nil }
    }

    public func lookup(volumeID: UInt16) -> Entry? {
        state.withLock { $0.entries[volumeID] }
    }
}

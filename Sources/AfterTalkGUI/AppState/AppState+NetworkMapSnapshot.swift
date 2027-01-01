// AppState+NetworkMapSnapshot.swift
// AfterTalkGUI

import AfterTalkClient
import Foundation

extension AppState {
    /// Resolves the Level-1 local system display name:
    /// - Browser WASI `/demo/`: browser P2P display name (falling back to the Computer Name).
    /// - macOS & Linux: the Computer Name in Settings > Network.
    func resolvedNetworkMapHubName() -> String {
        if PlatformBridge.isBrowserHosted {
            let p2pName = p2pService.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !p2pName.isEmpty && p2pName.caseInsensitiveCompare("AfterTalk") != .orderedSame {
                return p2pName
            }
        }
        return computerName.name
    }

    /// The Network Map of everything AfterTalk's services see now.
    func buildNetworkMapSnapshot() -> NetworkMapSnapshot {
        var collector = NetworkMapCollector(self)
        networkMapState.builds.update(for: collector.collect())
        let snapshot = networkMapState.builds.snapshot
        gameLobbies.update(for: snapshot, app: self)
        return snapshot
    }
}

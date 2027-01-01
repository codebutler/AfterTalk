// AppState+NetworkMapSnapshot.swift
// AfterTalkGUI

import AfterTalkClient
import Foundation

extension AppState {
    /// The Network Map of everything AfterTalk's services see now.
    func buildNetworkMapSnapshot() -> NetworkMapSnapshot {
        var collector = NetworkMapCollector(self)
        networkMapState.builds.update(for: collector.collect())
        let snapshot = networkMapState.builds.snapshot
        gameLobbies.update(for: snapshot, app: self)
        return snapshot
    }
}

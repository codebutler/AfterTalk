// AppState+NetworkMapSnapshot.swift
// AfterTalkGUI

import AfterTalkClient
import Foundation

extension AppState {
    /// Resolves the Level-1 local system display name:
    /// - Browser WASI `/demo/`: browser P2P display name (falling back to File Sharing server name / `"AfterTalk"`).
    /// - macOS & Linux: File Sharing server name / `Host.current().localizedName` (falling back to `"AfterTalk"` only if empty).
    func resolvedNetworkMapHubName() -> String {
        if case .remote(let session) = remoteHost.sessionMode {
            let remoteName = session.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remoteName.isEmpty {
                return remoteName
            }
        }
        if PlatformBridge.isBrowserHosted {
            let p2pName = p2pService.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !p2pName.isEmpty && p2pName.caseInsensitiveCompare("AfterTalk") != .orderedSame {
                return p2pName
            }
        }
        let serverName = fileSharingService.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !serverName.isEmpty {
            return serverName
        }
        let hostName = PlatformBridge.localSystemDisplayName().trimmingCharacters(in: .whitespacesAndNewlines)
        if !hostName.isEmpty {
            return hostName
        }
        return "AfterTalk"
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

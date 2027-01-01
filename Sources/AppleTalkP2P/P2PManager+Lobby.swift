// P2PManager+Lobby.swift
// AppleTalkP2P
//
// The chat Lobby on the links to trusted peers (`docs/P2P_PROTOCOL.md` section 11).

#if !os(WASI)

public import AfterTalkChat
public import AppleTalkCore
import Foundation
import Utilities

extension P2PManager {
    static func makeLobby(identity: NodeIdentity, trustStore: TrustStore, nodeName: String) -> LobbyService {
        // Next to the list of peers. A node that keeps that in memory keeps this in memory too.
        let file = trustStore.storageURL?.deletingLastPathComponent().appendingPathComponent("lobby.json")
        let storage = file.map { file in
            LobbyService.Storage(
                load: { try? Data(contentsOf: file) },
                // Only for the owner: the messages are as private as the links.
                replace: { contents in
                    try InterProcessFileLock.withExclusiveLock(for: file) {
                        try PrivateFile.write(contents(try? Data(contentsOf: file)), to: file)
                    }
                }
            )
        }
        return LobbyService(keys: identity.lobbyKeys, nodeName: nodeName, storage: storage)
    }

    /// Lets the people at this computer and the Macs on `networks` into the Lobby, until ``stop()``. Without
    /// it, this node only passes on what others say.
    @discardableResult
    public func openLobbyRoom(on networks: AppleTalkNetworks) async -> LobbyRoom {
        if let lobbyRoom { return lobbyRoom }
        let room = LobbyRoom(lobby, on: networks)
        lobbyRoom = room
        await room.start()
        return room
    }

    /// Turns the Lobby on or off, as the settings say.
    func applyLobbySettings() async {
        await lobby.setNodeName(config.displayName)
        if config.lobbyEnabled { await lobby.start() } else { await lobby.stop() }
    }

    /// Connects the Lobby to the link of a trusted peer, which carries data now. Public Guests are
    /// strangers and take no part.
    func joinLobby(peerID key: String) async {
        guard let session = activeSessions[key], !session.isPublicGuest, session.lobbyLink == nil else { return }
        let upstream = session.linkFanout.upstream
        let (lobby, link) = (lobby, UUID())
        // Before the first `await`, so that whoever ends the session finds the link.
        activeSessions[key]?.lobbyLink = link
        session.linkFanout.setLobbyHandler { await lobby.receive($0, from: link) }
        await lobby.connect(link) { message in
            try await upstream.sendControl(JSONEncoder().encode(P2PControlMessage.lobby(message)))
        }
        // The session ended in the meantime, maybe before the Lobby had the link.
        if activeSessions[key]?.lobbyLink != link { await lobby.disconnect(link) }
    }
}

#endif

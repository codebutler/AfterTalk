// LobbyIdentity.swift
// AfterTalkChat
//
// The keys that a node uses in the Lobby (docs/P2P_PROTOCOL.md section 11.1).

#if !os(WASI)

public import Foundation
public import HybridCrypto

/// A node's keys in the Lobby: the same algorithms as for peers, with keys of their own.
///
/// They come from the seed of the peer identity, so a backup covers them too, but nobody can get from
/// one to the other. Everyone in the Lobby sees the Lobby ID, and only peers see the peer ID.
public struct LobbyIdentity: LobbyKeys {
    /// Names the purpose of the signatures.
    static let context = "aftertalk.lobby.v1"

    public let keys: NodeKeys
    public let author: Data
    public let publicKeys: Data

    /// - Parameter seed: The seed of the node's peer identity.
    public init(peerSeed seed: Data) throws {
        keys = try NodeKeys(seed: NodeKeys.deriveSecret("lobby", from: seed))
        author = keys.publicKeys.id
        publicKeys = keys.publicKeys.bundle
    }

    public func sign(_ content: Data) throws -> Data { try keys.sign(content, context: Self.context) }

    public func author(of publicKeys: Data) -> Data? { NodePublicKeys(bundle: publicKeys)?.id }

    public func isValid(_ signature: Data, for content: Data, publicKeys: Data) -> Bool {
        guard let keys = NodePublicKeys(bundle: publicKeys) else { return false }
        return HybridSignature.verify(signature, for: content, context: Self.context, publicKey: keys.signingKey)
    }
}

#endif

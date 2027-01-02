// LobbySealed.swift
// AfterTalkChat

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Something in the Lobby that only one node can read (docs/P2P_PROTOCOL.md section 11.7).
///
/// It travels as a line, so that it also reaches a node that is switched off now. Everyone sees who sent
/// something sealed and when, but not to whom:
///
///     body      = SealedMessage(plaintext), which begins with the byte 0x01. JSON never does.
///     plaintext = kind (1B) || Lobby ID of the author (32B) || payload
///
/// The author in the plaintext stops others from sending a copy of the body as their own.
public struct LobbySealed: Sendable, Equatable, Identifiable {
    /// What the sealed text is, as it is sent.
    public enum Kind: UInt8, Sendable {
        /// Asks to become a trusted peer.
        case linkRequest = 1
        /// A message for one person.
        case message = 2
    }

    /// The place in the order, which also tells when it was sent and by whom.
    public let id: LobbyStamp
    public let kind: Kind
    public let payload: Data

    public var author: Data { id.run.author }

    static func isSealed(_ body: Data) -> Bool { body.first == 1 }

    static func body(
        _ kind: Kind, _ payload: Data, from keys: any LobbyKeys, to recipient: Data
    ) throws -> Data {
        try keys.seal(Data([kind.rawValue]) + keys.author + payload, to: recipient)
    }

    /// - Returns: `nil` if it is for somebody else, of an unknown kind, or copied from another author.
    init?(_ record: LobbyRecord, keys: any LobbyKeys) {
        guard record.kind == .line, Self.isSealed(record.body), let plaintext = keys.open(record.body),
              plaintext.count >= 33, let kind = plaintext.first.flatMap(Kind.init(rawValue:)),
              plaintext.dropFirst().prefix(32) == record.stamp.run.author else { return nil }
        id = record.stamp
        self.kind = kind
        payload = Data(plaintext.dropFirst(33))
    }
}

// RoomHeadcount.swift
// AfterTalkChat

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore

/// The question how many people are in a room, for lists of rooms. It is the request "Info" of our own protocol,
/// which a room answers without a login (docs/CLASSIC_CHAT_PROTOCOL.md section 2.1).
public enum RoomHeadcount {
    /// Rooms with this NBP name understand the question. Rooms of GlobalTalk Chat don't have it.
    public static let nbpType = RoomProtocol.nbpType

    /// The ATP request: operation 1 (Info), version, two zeros, and no data. One packet answers it.
    public static func request(transactionID: UInt16) -> Data {
        ATPPacketBuilder.requestPacket(
            transactionID: transactionID, userBytes: 1 << 24 | UInt32(RoomProtocol.version) << 16, payload: Data(),
            exactlyOnce: false, bitmap: ATPPacketBuilder.bitmapSingle
        )
    }

    /// The number in the room's answer: kind (1), people (2), name and note.
    public static func people(in answer: ATPHeader) -> Int? {
        guard answer.isResponse, answer.bitmapOrSeq == 0, answer.userBytes == RoomProtocol.Result.done.userBytes else { return nil }
        let data = [UInt8](answer.payload.prefix(3))
        guard data.count == 3, data[0] == 1 || data[0] == 2 else { return nil }
        return Int(data[1]) << 8 | Int(data[2])
    }
}

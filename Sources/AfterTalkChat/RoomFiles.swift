// RoomFiles.swift
// AfterTalkChat
//
// Files that one Mac with AfterTalk Chat sends to another. The room only passes them on
// (docs/CLASSIC_CHAT_PROTOCOL.md section 7).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore
import Utilities

/// What is known about a file before it is sent, as in a message: size of everything that is sent (4), type (4),
/// creator (4).
struct RoomFile: Equatable {
    static let maxSize: UInt32 = 0x7FFF_FFFF  // The largest file of a Mac (Inside Macintosh: Files, p. 1-54)

    let size: UInt32
    let type: UInt32
    let creator: UInt32

    var encoded: Data {
        var data = Data()
        for number in [size, type, creator] { data.appendUInt32BE(number) }
        return data
    }
}

/// What happens to a file that was offered.
enum RoomFileStep: UInt8 {
    case accepted = 1
    /// Declined by the one, or taken back by the other, or stopped by either.
    case ended
    /// The other Mac has all of it.
    case arrived
}

/// A file on its way from one Mac to another. The room holds no more of it than the receiving Mac will ask for next, so
/// its size doesn't matter here.
struct RoomTransfer {
    /// More than a Mac takes with one request, so that the two need not take turns.
    static let window = 16 * 1_024
    /// Files of one Mac that wait for an answer or are on their way.
    static let maxOpen = 4

    let from: RoomDesk.Client
    let to: RoomDesk.Client
    let name: String
    let size: UInt32
    private(set) var isAccepted = false
    private var start = 0
    private var bytes = Data()

    init(from: RoomDesk.Client, to: RoomDesk.Client, name: String, size: UInt32) {
        (self.from, self.to, self.name, self.size) = (from, to, name, size)
    }

    /// Where the sender goes on.
    var wanted: Int { start + bytes.count }

    mutating func accept() { isAccepted = true }

    /// Takes a piece if it is the next one and there is room for it. Any other is sent again when it is wanted.
    mutating func put(_ data: Data, at offset: Int) {
        guard offset == wanted, bytes.count + data.count <= Self.window, offset + data.count <= Int(size) else { return }
        bytes += data
    }

    /// What is there from `offset` on. The receiving Mac has everything before it.
    mutating func get(from offset: Int, limit: Int) -> Data {
        if offset < start || offset > wanted {
            // It starts again at another place, and so does the sender.
            (start, bytes) = (min(offset, Int(size)), Data())
        } else {
            bytes = Data(bytes.dropFirst(offset - start))
            start = offset
        }
        return bytes.prefix(limit)
    }
}

extension RoomDesk {
    /// A file that `client` sends or gets.
    func transfer(_ event: UInt32, for client: Client) -> RoomTransfer? {
        transfers[event].flatMap { $0.from == client || $0.to == client ? $0 : nil }
    }
}

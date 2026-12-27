// AppleTalkDatagram.swift
// AppleTalkCore
//
// Decoded Datagram Delivery Protocol (DDP) datagram value container per
// Inside AppleTalk, Second Edition (1990), Chapter 4 (pp. 4-9, 4-13 to 4-17,
// Figures 4-3 & 4-4) and Appendix C (pp. C-6 to C-8, Figures C-3 & C-4).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

#if canImport(ObjectiveC)
/// A decoded AppleTalk Datagram Delivery Protocol (DDP) packet carrying source/destination
/// internet socket addresses, DDP protocol type, and `0...586` bytes of DDP payload
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-13–4-17, Figs. 4-3 & 4-4).
///
/// Conforms to `NSSecureCoding` on Darwin platforms so datagrams can cross the XPC boundary
/// between `AfterTalkFS` / `AfterTalkGUI` and `AfterTalkHelper`.
@objc(AppleTalkDatagram)
public final class AppleTalkDatagram: NSObject, NSSecureCoding, @unchecked Sendable {
    public static let supportsSecureCoding: Bool = true

    /// 16-bit DDP source network number (extended header bytes 6–7, Ch. 4 Fig. 4-4 p. 4-16; `0` for short header).
    public let sourceNet: UInt16
    /// 8-bit DDP source node ID (extended header byte 9, Ch. 4 Fig. 4-4 p. 4-16).
    public let sourceNode: UInt8
    /// 8-bit DDP source socket number (extended byte 11 / short byte 3, Ch. 4 Figs. 4-3 & 4-4).
    public let sourceSocket: UInt8
    /// 16-bit DDP destination network number (extended header bytes 4–5, Ch. 4 Fig. 4-4 p. 4-16).
    public let destinationNet: UInt16
    /// 8-bit DDP destination node ID (extended header byte 8, Ch. 4 Fig. 4-4 p. 4-16; `0xFF` = broadcast).
    public let destinationNode: UInt8
    /// 8-bit DDP destination socket number (extended byte 10 / short byte 2, Ch. 4 Figs. 4-3 & 4-4).
    public let destinationSocket: UInt8
    /// 8-bit DDP protocol type (extended byte 12 / short byte 4; Ch. 4 p. 4-9 & App. C Fig. C-3 p. C-7:
    /// `1`=RTMP Data, `2`=NBP, `3`=ATP, `4`=AEP, `5`=RTMP Request, `6`=ZIP, `7`=ADSP, `22`=MacIP).
    public let protocolType: UInt8
    /// DDP datagram data payload (`0...586` bytes per Ch. 4 p. 4-13 & App. C p. C-6).
    public let payload: Data
    /// The hardware address the frame carrying this datagram came from,
    /// when it came off a link. Only for the reply to this datagram itself
    /// (`AppleTalkNode` answers an NBP lookup or an echo request at the MAC
    /// that asked); never an address mapping.
    public let linkSource: [UInt8]?

    /// Create a decoded DDP datagram.
    public init(
        sourceNet: UInt16,
        sourceNode: UInt8,
        sourceSocket: UInt8,
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        linkSource: [UInt8]? = nil
    ) {
        self.sourceNet = sourceNet
        self.sourceNode = sourceNode
        self.sourceSocket = sourceSocket
        self.destinationNet = destinationNet
        self.destinationNode = destinationNode
        self.destinationSocket = destinationSocket
        self.protocolType = protocolType
        self.payload = payload
        self.linkSource = linkSource
    }

    /// Decode an `AppleTalkDatagram` from an `NSSecureCoding` XPC archive, validating every integer width.
    public required convenience init?(coder: NSCoder) {
        let keys = [
            "sourceNet", "sourceNode", "sourceSocket",
            "destinationNet", "destinationNode", "destinationSocket",
            "protocolType"
        ]
        for key in keys {
            guard coder.containsValue(forKey: key) else { return nil }
        }
        guard let sourceNet = UInt16(exactly: coder.decodeInt32(forKey: "sourceNet")),
              let sourceNode = UInt8(exactly: coder.decodeInt32(forKey: "sourceNode")),
              let sourceSocket = UInt8(exactly: coder.decodeInt32(forKey: "sourceSocket")),
              let destinationNet = UInt16(exactly: coder.decodeInt32(forKey: "destinationNet")),
              let destinationNode = UInt8(exactly: coder.decodeInt32(forKey: "destinationNode")),
              let destinationSocket = UInt8(exactly: coder.decodeInt32(forKey: "destinationSocket")),
              let protocolType = UInt8(exactly: coder.decodeInt32(forKey: "protocolType")),
              let payload = coder.decodeObject(of: NSData.self, forKey: "payload") as Data? else {
            return nil
        }
        self.init(
            sourceNet: sourceNet,
            sourceNode: sourceNode,
            sourceSocket: sourceSocket,
            destinationNet: destinationNet,
            destinationNode: destinationNode,
            destinationSocket: destinationSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    /// Encode this datagram into an `NSSecureCoding` XPC archive.
    public func encode(with coder: NSCoder) {
        coder.encode(Int32(sourceNet), forKey: "sourceNet")
        coder.encode(Int32(sourceNode), forKey: "sourceNode")
        coder.encode(Int32(sourceSocket), forKey: "sourceSocket")
        coder.encode(Int32(destinationNet), forKey: "destinationNet")
        coder.encode(Int32(destinationNode), forKey: "destinationNode")
        coder.encode(Int32(destinationSocket), forKey: "destinationSocket")
        coder.encode(Int32(protocolType), forKey: "protocolType")
        coder.encode(payload as NSData, forKey: "payload")
    }
}
#else
/// A decoded AppleTalk Datagram Delivery Protocol (DDP) packet for non-Darwin platforms
/// (Linux/WASI, without `NSSecureCoding`), per *Inside AppleTalk, 2nd Ed.*, Ch. 4
/// (pp. 4-13–4-17, Figs. 4-3 & 4-4) and App. C (pp. C-6–C-8).
public final class AppleTalkDatagram: @unchecked Sendable {
    /// 16-bit DDP source network number (extended header bytes 6–7, Ch. 4 Fig. 4-4).
    public let sourceNet: UInt16
    /// 8-bit DDP source node ID (extended header byte 9, Ch. 4 Fig. 4-4).
    public let sourceNode: UInt8
    /// 8-bit DDP source socket number (extended byte 11 / short byte 3, Ch. 4 Figs. 4-3 & 4-4).
    public let sourceSocket: UInt8
    /// 16-bit DDP destination network number (extended header bytes 4–5, Ch. 4 Fig. 4-4).
    public let destinationNet: UInt16
    /// 8-bit DDP destination node ID (extended header byte 8, Ch. 4 Fig. 4-4; `0xFF` = broadcast).
    public let destinationNode: UInt8
    /// 8-bit DDP destination socket number (extended byte 10 / short byte 2, Ch. 4 Figs. 4-3 & 4-4).
    public let destinationSocket: UInt8
    /// 8-bit DDP protocol type (Ch. 4 p. 4-9 & App. C Fig. C-3 p. C-7).
    public let protocolType: UInt8
    /// DDP datagram data payload (`0...586` bytes per Ch. 4 p. 4-13 & App. C p. C-6).
    public let payload: Data
    /// The hardware address the frame carrying this datagram came from,
    /// when it came off a link. Only for the reply to this datagram itself
    /// (`AppleTalkNode` answers an NBP lookup or an echo request at the MAC
    /// that asked); never an address mapping.
    public let linkSource: [UInt8]?

    /// Create a decoded DDP datagram.
    public init(
        sourceNet: UInt16,
        sourceNode: UInt8,
        sourceSocket: UInt8,
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        linkSource: [UInt8]? = nil
    ) {
        self.sourceNet = sourceNet
        self.sourceNode = sourceNode
        self.sourceSocket = sourceSocket
        self.destinationNet = destinationNet
        self.destinationNode = destinationNode
        self.destinationSocket = destinationSocket
        self.protocolType = protocolType
        self.payload = payload
        self.linkSource = linkSource
    }
}
#endif

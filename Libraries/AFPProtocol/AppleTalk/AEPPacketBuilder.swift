// AEPPacketBuilder.swift
// AFPProtocol
//
// Re-exports canonical AppleTalk Echo Protocol (AEP) types from AppleTalkCore
// for source compatibility with callers importing only AFPProtocol.
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 6: AppleTalk Echo Protocol
//   (pp. 6-1 to 6-4, Figure 6-1 p. 6-3)
// - Inside AppleTalk, Second Edition (1990), Appendix C: AEP parameters (p. C-9)

public import AppleTalkCore

/// Re-export of ``AppleTalkCore/AEPConstants`` (DDP type `4`, Echoer SAS `4`,
/// Echo Request `1`, Echo Reply `2`, max data `585` bytes; *Inside AppleTalk, 2nd Ed.*, Ch. 6 & App. C p. C-9).
public typealias AEPConstants = AppleTalkCore.AEPConstants

/// Re-export of ``AppleTalkCore/AEPPacketBuilder`` (pure AEP packet validation, encoding,
/// and decoding per *Inside AppleTalk, 2nd Ed.*, Ch. 6 pp. 6-2–6-4, Fig. 6-1).
public typealias AEPPacketBuilder = AppleTalkCore.AEPPacketBuilder

/// Re-export of ``AppleTalkCore/AEPPacket`` (parsed Echo Request / Echo Reply payload
/// per *Inside AppleTalk, 2nd Ed.*, Ch. 6 Fig. 6-1 p. 6-3).
public typealias AEPPacket = AppleTalkCore.AEPPacket

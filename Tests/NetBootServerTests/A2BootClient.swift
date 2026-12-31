// A2BootClient.swift
// NetBootServerTests
//
// Small Apple II boot client that downloads from the a2boot server under test.

import AppleTalkCore
import Foundation
@testable import NetBootServer

/// Errors thrown by ``A2BootClient``.
enum A2BootClientError: Error, LocalizedError, Equatable, Sendable {
    case timeout
    case malformedResponse
    case maxBlocksExceeded(UInt16)

    var errorDescription: String? {
        switch self {
        case .timeout:
            return "Timed out waiting for an a2boot ATP response."
        case .malformedResponse:
            return "Received a malformed a2boot ATP response."
        case .maxBlocksExceeded(let limit):
            return "a2boot download exceeded safety limit of \(limit) blocks without receiving EOF."
        }
    }
}

/// Lightweight Apple II `a2boot` ATP client mirroring the Apple //e Workstation Card (`NetBoot_LC.s`)
/// and Apple IIgs ROM Stage 0–2 boot block fetcher for tests.
enum A2BootClient {
    /// Fetch a single 512-byte boot block from `server` over ATP (`TReq` -> `TResp`, optional `TRel` for XO).
    static func fetchBlock(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        server: AppleTalkAddress,
        kind: A2BootFileKind,
        blockNumber: UInt16,
        transactionID: UInt16,
        exactlyOnce: Bool = false,
        timeout: Duration = .seconds(2)
    ) async throws -> (isEOF: Bool, data: Data, header: ATPHeader) {
        let req = A2BootRequest(kind: kind, blockNumber: blockNumber)
        let pkt = req.encodeATPPacket(transactionID: transactionID, exactlyOnce: exactlyOnce, bitmap: 0x01)
        let answer: ATPHeader
        do {
            answer = try await io.atpRequest(pkt, to: server, from: localSocket, timeout: timeout)
        } catch ATPRequesterError.timeout {
            throw A2BootClientError.timeout
        }
        return (A2BootResponse.isEOF(answer), answer.payload, answer)
    }

    /// Download an entire Apple II boot stage file (`ProDOS16 Boot Blocks`, `Apple //e Boot Blocks`,
    /// or `ProDOS16 Image`) starting at block 0 until the server returns `statusEOF` (`0x01`),
    /// matching `NetBoot_LC.s` `ATPBoot`.
    static func fetchFile(
        io: any AppleTalkDatagramIO,
        localSocket: UInt8,
        server: AppleTalkAddress,
        kind: A2BootFileKind,
        exactlyOnce: Bool = false,
        maxBlocks: UInt16 = 2048,
        timeout: Duration = .seconds(2)
    ) async throws -> (data: Data, blocksReceived: UInt16) {
        var assembled = Data()
        var block: UInt16 = 0
        var tid: UInt16 = 1

        while block < maxBlocks {
            let reply = try await fetchBlock(
                io: io,
                localSocket: localSocket,
                server: server,
                kind: kind,
                blockNumber: block,
                transactionID: tid,
                exactlyOnce: exactlyOnce,
                timeout: timeout
            )
            tid &+= 1
            if reply.isEOF {
                return (assembled, block)
            }
            assembled.append(reply.data)
            block &+= 1
        }
        throw A2BootClientError.maxBlocksExceeded(maxBlocks)
    }
}

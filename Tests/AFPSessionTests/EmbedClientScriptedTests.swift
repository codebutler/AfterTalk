// EmbedClientScriptedTests.swift
// AFPSessionTests
//
// The client ops' defensive branches against a scripted server (an
// AFPTransport whose replies the test writes): short and stuck FPWrites,
// over-long and empty FPReads, the set-length bitmap retry, and logins that
// must echo the server's ID or reject a 2-Way proof that does not verify.

import Foundation
import Testing
import AppleTalkCore
@testable import AFPProtocol
import AFPSession
import Shared
@testable import AfterTalkEmbedKit
import Utilities

/// An AFP transport whose every reply comes from `reply`; it records each
/// command block (and FPWrite's data) it was given.
final class ScriptedAFPTransport: AFPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(command: [UInt8], data: [UInt8]?)] = []
    private let reply: @Sendable ([UInt8], [UInt8]?) throws -> [UInt8]

    init(_ reply: @escaping @Sendable ([UInt8], [UInt8]?) throws -> [UInt8]) {
        self.reply = reply
    }

    var sent: [(command: [UInt8], data: [UInt8]?)] { lock.withLock { log } }

    func connect() async throws {}
    func disconnect() async {}
    func getServerStatus() async throws -> Data { Data() }
    func openSession() async throws {}

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        let block = [UInt8](commandData)
        lock.withLock { log.append((block, nil)) }
        return Data(try reply(block, nil))
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        let block = [UInt8](commandData), data = [UInt8](writeData)
        lock.withLock { log.append((block, data)) }
        return Data(try reply(block, data))
    }
}

private func be32(_ v: Int32) -> [UInt8] {
    let u = UInt32(bitPattern: v)
    return [UInt8(u >> 24), UInt8((u >> 16) & 0xFF), UInt8((u >> 8) & 0xFF), UInt8(u & 0xFF)]
}

private func be32At(_ bytes: [UInt8], _ at: Int) -> Int32 {
    Int32(bitPattern: UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3]))
}

/// Runs one client op against `transport`; the status a host would see.
private func run(_ op: EmbedOp, on transport: ScriptedAFPTransport, _ fill: (inout RecordWriter) -> Void) async -> (Int32, [UInt8]) {
    var writer = RecordWriter()
    fill(&writer)
    let session = AFPSession(config: AFPSessionConfig(transport: .appleTalk(EtherTalkLink(interface: "test"))), transport: transport)
    do {
        return (0, try await EmbedClientOps.perform(op, RecordReader(writer.buffer), on: session))
    } catch {
        return EmbedStation.failure(error)
    }
}

@Suite("Embed client ops against a scripted server")
struct EmbedClientScriptedTests {
    @Test("A server that writes fewer bytes than sent: the write continues from the offset it returns")
    func shortWrites() async throws {
        // Takes at most 1000 bytes of each FPWrite.
        let transport = ScriptedAFPTransport { block, data in
            let offset = be32At(block, 4)
            return be32(offset + Int32(min(data?.count ?? 0, 1000)))
        }
        let payload = (0..<6000).map { UInt8($0 & 0xFF) }
        let (status, out) = await run(.clientForkWrite, on: transport) { $0.u16(5); $0.u32(100); $0.bytes(payload) }
        #expect(status == 0)
        var reader = RecordReader(out)
        #expect(try reader.u32() == 6100)
        let writes = transport.sent
        #expect(writes.count == 6)
        // Each FPWrite starts where the last one ended, with the bytes from there.
        for (index, write) in writes.enumerated() {
            #expect(be32At(write.command, 4) == Int32(100 + index * 1000))
            #expect(write.data?.first == payload[index * 1000])
            #expect((write.data?.count ?? 0) <= AFPWire.quantum)
        }
    }

    @Test("A server whose FPWrite does not move forward, or claims more than was sent, fails the write")
    func stuckWrites() async {
        let stuck = ScriptedAFPTransport { block, _ in be32(be32At(block, 4)) }
        #expect(await run(.clientForkWrite, on: stuck) { $0.u16(5); $0.u32(0); $0.bytes([1, 2, 3]) }.0 == EmbedStatus.failed.rawValue)
        #expect(stuck.sent.count == 1)
        let greedy = ScriptedAFPTransport { block, data in be32(be32At(block, 4) + Int32(data?.count ?? 0) + 1) }
        #expect(await run(.clientForkWrite, on: greedy) { $0.u16(5); $0.u32(0); $0.bytes([1, 2, 3]) }.0 == EmbedStatus.failed.rawValue)
        let short = ScriptedAFPTransport { _, _ in [0, 1] }
        #expect(await run(.clientForkWrite, on: short) { $0.u16(5); $0.u32(0); $0.bytes([1]) }.0 == AFPResultCode.paramErr.rawValue)
    }

    @Test("FPRead replies longer than asked are cut; an empty reply ends the read; EOF with data is success")
    func reads() async throws {
        // 5000 bytes for every 4624 asked.
        let long = ScriptedAFPTransport { _, _ in [UInt8](repeating: 7, count: 5000) }
        let (status, out) = await run(.clientForkRead, on: long) { $0.u16(1); $0.u32(0); $0.u32(10_000) }
        #expect(status == 0 && out.count == 10_000)
        #expect(long.sent.count == 3)

        // 100 bytes, then nothing (no EOF): stop with what arrived.
        let calls = Counter()
        let dry = ScriptedAFPTransport { _, _ in calls.next() == 0 ? [UInt8](repeating: 1, count: 100) : [] }
        let (dryStatus, dryOut) = await run(.clientForkRead, on: dry) { $0.u16(1); $0.u32(0); $0.u32(50_000) }
        #expect(dryStatus == 0 && dryOut.count == 100)
        #expect(dry.sent.count == 2)

        // EOF carrying data: the data, successfully, and no further request.
        let eof = ScriptedAFPTransport { _, _ in
            throw AFPError.afpError(code: AFPResultCode.eofErr.rawValue, payload: Data([9, 9, 9]))
        }
        let (eofStatus, eofOut) = await run(.clientForkRead, on: eof) { $0.u16(1); $0.u32(0); $0.u32(10) }
        #expect(eofStatus == 0 && eofOut == [9, 9, 9])
        #expect(eof.sent.count == 1)
        // Zero bytes asked: no request at all.
        let none = ScriptedAFPTransport { _, _ in [] }
        #expect(await run(.clientForkRead, on: none) { $0.u16(1); $0.u32(0); $0.u32(0) }.1.isEmpty)
        #expect(none.sent.isEmpty)
    }

    @Test("Set length retries with the resource fork's bit when the server answers BitmapErr")
    func setLengthRetry() async {
        let transport = ScriptedAFPTransport { block, _ in
            guard block[4] == 0x04 else { throw AFPError.afpError(code: AFPResultCode.bitmapErr.rawValue) }
            return []
        }
        let (status, _) = await run(.clientForkSetLength, on: transport) { $0.u16(3); $0.u32(77) }
        #expect(status == 0)
        #expect(transport.sent.map { Array($0.command[4...5]) } == [[0x02, 0x00], [0x04, 0x00]])
        #expect(be32At(transport.sent[1].command, 6) == 77)
        // Any other error is not retried.
        let refused = ScriptedAFPTransport { _, _ in throw AFPError.afpError(code: AFPResultCode.accessDenied.rawValue) }
        #expect(await run(.clientForkSetLength, on: refused) { $0.u16(3); $0.u32(77) }.0 == AFPResultCode.accessDenied.rawValue)
        #expect(refused.sent.count == 1)
    }

    @Test("Randnum logins echo the server's ID; a 2-Way proof that does not verify fails and logs out")
    func randnumLogins() async throws {
        let password = Array("pw".utf8)
        let random: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        for twoWay in [false, true] {
            let transport = ScriptedAFPTransport { block, _ in
                switch block[0] {
                case 0x12: throw AFPError.afpError(code: AFPResultCode.authContinue.rawValue, payload: Data([0xBE, 0xEF] + random))
                case 0x13: return twoWay ? [UInt8](repeating: 0x55, count: 8) : []  // a wrong proof
                default: return []
                }
            }
            let client = AFPClient(transport: transport)
            let method: AFPLoginMethod = twoWay ? .twoWayRandnum : .randnum
            var failure: (any Error)?
            do { try await client.login(method: method, user: Array("Al".utf8), password: password) } catch { failure = error }
            let cont = try #require(transport.sent.first { $0.command[0] == 0x13 })
            #expect(Array(cont.command[0...3]) == [0x13, 0, 0xBE, 0xEF])
            let key = Data(AFPWire.desKey(password, shift: twoWay))
            #expect(Array(cont.command[4..<12]) == [UInt8](try DESEncryptor.encrypt(Data(random), key: key)))
            #expect(cont.command.count == (twoWay ? 20 : 12))
            if twoWay {
                #expect(failure != nil)
                #expect(transport.sent.last?.command == [0x14, 0])  // logged out again
                #expect(EmbedStation.failure(try #require(failure)).0 == EmbedStatus.failed.rawValue)
            } else {
                #expect(failure == nil)
            }
        }
    }

    @Test("Randnum: a server that answers FPLogin without a challenge, or with a short one, fails")
    func badChallenges() async {
        for reply in [nil, Data([1, 2, 3])] as [Data?] {
            let transport = ScriptedAFPTransport { block, _ in
                guard block[0] == 0x12 else { return [] }
                if let reply { throw AFPError.afpError(code: AFPResultCode.authContinue.rawValue, payload: reply) }
                return []
            }
            let client = AFPClient(transport: transport)
            await #expect(throws: (any Error).self) {
                try await client.login(method: .randnum, user: Array("Al".utf8), password: [1])
            }
            #expect(!transport.sent.contains { $0.command[0] == 0x13 })
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}

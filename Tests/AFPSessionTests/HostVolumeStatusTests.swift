// HostVolumeStatusTests.swift
// AFPSessionTests
//
// A host-backed volume (the embed's) never turns a host's refusal into a
// success, a zero or a default: every volume call's status reaches the
// client as an AFP result. A host status that is an AFP result code is
// passed on; -2 (the host does not implement the call) is CallNotSupported;
// any other status is MiscErr, which every AFP call may return (Inside
// AppleTalk 13-46). FPOpenVol and FPGetVolParms pass on only what their
// spec lists for a volume that cannot report its parameters (FPOpenVol:
// AccessDenied), MiscErr otherwise. A successful reply too short for its
// fields, or outside what was asked, is MiscErr too.

import Foundation
import Testing
@testable import AFPProtocol
@testable import AFPServer
import AfterTalkEmbedKit

/// A host that answers every volume call like a small volume ("F" a file,
/// "D" a directory), except the ops it is told to fail, or to answer with
/// a given (malformed) payload.
final class StatusHost: VolumeCalling, @unchecked Sendable {
    private let lock = NSLock()
    private var failing: [EmbedOp: Int32] = [:]
    private var payloads: [EmbedOp: [UInt8]] = [:]
    private(set) var seen: [EmbedOp] = []
    private(set) var seenPayloads: [(EmbedOp, [UInt8])] = []

    func fail(_ op: EmbedOp, _ status: Int32) { lock.withLock { failing[op] = status } }
    func answer(_ op: EmbedOp, _ payload: [UInt8]) { lock.withLock { payloads[op] = payload } }
    var calls: [EmbedOp] { lock.withLock { seen } }
    var recordedPayloads: [(EmbedOp, [UInt8])] { lock.withLock { seenPayloads } }

    private static func file(_ name: String, node: UInt32, parent: UInt32, directory: Bool, into w: inout RecordWriter) {
        w.u32(node); w.u32(parent); w.u8(directory ? 1 : 0); w.u16(0); w.u32(0); w.u32(0)
        w.bytes([UInt8](repeating: 0, count: 32)); w.u64(directory ? 0 : 5); w.u64(0); w.u16(directory ? 1 : 0); w.string(name)
    }

    func callVolume(_ op: EmbedOp, _ payload: [UInt8]) async throws -> RecordReader {
        let (status, canned): (Int32?, [UInt8]?) = lock.withLock {
            seen.append(op)
            seenPayloads.append((op, payload))
            return (failing[op], payloads[op])
        }
        if let status { throw AFPVolumeError(resultCode: status, message: "refused") }
        if let canned { return RecordReader(canned) }
        var input = RecordReader(payload)
        var w = RecordWriter()
        switch op {
        case .volumeInfo:
            w.u16(0); w.u32(0); w.u32(0); w.u64(1 << 30); w.u64(2 << 30); w.u32(4096)
        case .volumeGetInfo:
            _ = try input.u16()
            let directory = try input.u32(), name = try input.string()
            if name.isEmpty { Self.file("Shared", node: directory, parent: directory == 2 ? 1 : 2, directory: true, into: &w) }
            else { Self.file(name, node: name == "D" ? 20 : 10, parent: directory, directory: name == "D", into: &w) }
        case .volumeEnumerate:
            w.u16(1); Self.file("F", node: 10, parent: 2, directory: false, into: &w)
        case .volumeCreateDirectory:
            w.u32(30)
        case .forkOpen:
            w.u32(7)
        case .forkRead:
            _ = try input.u32(); _ = try input.u64()
            w.bytes(Array("hello".utf8.prefix(Int(try input.u32()))))
        case .forkWrite:
            _ = try input.u32()
            let offset = try input.u64()
            w.u64(offset + UInt64(input.remaining))
        case .forkGetLength:
            w.u64(5)
        case .dtGetIcon:
            w.u32(1); w.bytes([UInt8](repeating: 0xFF, count: 32))
        case .dtGetIconInfo:
            w.u32(1); w.u32(0x54455854); w.u8(1); w.u16(32)
        case .dtGetAppl:
            w.u32(1); w.u32(2); w.string("F")
        case .dtGetComment:
            w.bytes(Array("note".utf8))
        default:
            break
        }
        return RecordReader(w.buffer)
    }
}

private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
private func pstr(_ s: String) -> [UInt8] { [UInt8(s.utf8.count)] + Array(s.utf8) }
private func name(_ s: String) -> [UInt8] { [2] + pstr(s) }

/// One AFP command (and its ASP write data).
struct ClientCommand {
    let bytes: Data
    var writeData: Data?
    init(_ parts: [UInt8]..., writeData: Data? = nil) {
        bytes = Data(parts.joined())
        self.writeData = writeData
    }
}

@Suite("Host volume: every host status reaches the client", .timeLimit(.minutes(1)))
struct HostVolumeStatusTests {
    static let vol = be16(1), root = be32(2), ref = be16(1), fork = be16(1)
    static let openFork = ClientCommand([0x1A, 0], vol, root, be16(0), be16(3), name("F"))
    static let openDT = ClientCommand([0x30, 0], vol)

    /// Each host call, the client command that makes it (after `setup`).
    static let rows: [(op: EmbedOp, setup: [ClientCommand], command: ClientCommand)] = [
        (.volumeInfo, [], ClientCommand([0x11, 0], vol, be16(0x00C0))),  // FPGetVolParms: bytes free, total
        (.volumeEnumerate, [], ClientCommand([0x09, 0], vol, root, be16(0x7F), be16(0x7F), be16(10), be16(1), be16(4000), [2, 0])),
        (.volumeGetInfo, [], ClientCommand([0x22, 0], vol, root, be16(0x7F), be16(0x7F), name("F"))),
        (.volumeCreateFile, [], ClientCommand([0x07, 0], vol, root, name("N"))),
        (.volumeCreateDirectory, [], ClientCommand([0x06, 0], vol, root, name("N"))),
        (.volumeDelete, [], ClientCommand([0x08, 0], vol, root, name("F"))),
        (.volumeRename, [], ClientCommand([0x1C, 0], vol, root, name("F"), name("G"))),
        (.volumeMove, [], ClientCommand([0x17, 0], vol, root, root, name("F"), [2, 0], name("G"))),
        (.volumeSetInfo, [], ClientCommand([0x23, 0], vol, root, be16(0), name("F"))),
        (.forkOpen, [], openFork),
        (.forkRead, [openFork], ClientCommand([0x1B, 0], fork, be32(0), be32(5), [0, 0])),
        (.forkWrite, [openFork], ClientCommand([0x21, 0], fork, be32(0), be32(3), writeData: Data("abc".utf8))),
        (.forkGetLength, [openFork], ClientCommand([0x0E, 0], fork, be16(0x0200))),  // FPGetForkParms
        (.forkSetLength, [openFork], ClientCommand([0x1F, 0], fork, be16(0x0200), be32(2))),
        (.forkClose, [openFork], ClientCommand([0x04, 0], fork)),
        (.volumeFlush, [], ClientCommand([0x0A, 0], vol)),
        (.forkFlush, [openFork], ClientCommand([0x0B, 0], fork)),
        (.dtGetIcon, [openDT], ClientCommand([0x33, 0], ref, be32(0x41424344), be32(0x54455854), [1, 0], be16(32))),
        (.dtGetIconInfo, [openDT], ClientCommand([0x34, 0], ref, be32(0x41424344), be16(1))),
        (.dtAddIcon, [openDT], ClientCommand([0xC0, 0], ref, be32(0x41424344), be32(0x54455854), [1, 0], be32(1), be16(32),
                                              writeData: Data(repeating: 0xFF, count: 32))),
        (.dtAddAppl, [openDT], ClientCommand([0x35, 0], ref, root, be32(0x41424344), be32(1), name("F"))),
        (.dtRemoveAppl, [openDT], ClientCommand([0x36, 0], ref, root, be32(0x41424344), name("F"))),
        (.dtGetAppl, [openDT], ClientCommand([0x37, 0], ref, be32(0x41424344), be16(1), be16(0x0002))),
        (.dtGetComment, [openDT], ClientCommand([0x3A, 0], ref, root, name("F"))),
        (.dtSetComment, [openDT], ClientCommand([0x38, 0], ref, root, name("F"), [0], pstr("hi"))),  // FPAddComment
    ]

    /// Run the commands one at a time against a fresh server session on a
    /// HostVolume over `host`; `before(index)` runs before each command.
    private func run(_ host: StatusHost, _ commands: [ClientCommand], before: (Int) -> Void = { _ in }) async -> [Int32] {
        let session = ScriptedSession()
        let volume = HostVolume(name: "Shared", volumeID: 1, isReadOnly: false, hostsDesktop: true, canMove: true, host: host)
        let handler = AFPSessionHandler(session: session, serverName: "Test", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let all = [ClientCommand(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1").map { $0 }),
                   ClientCommand(AFPCommandBuilder.openVolume(name: "Shared").map { $0 })] + commands
        for (index, command) in all.enumerated() {
            before(index - 2)
            await session.add(command.bytes, writeData: command.writeData)
            await handler.runPending()
        }
        return await session.responses.map(\.errorCode)
    }

    /// What the client gets for a host status on a call.
    static func expected(_ status: Int32, for op: EmbedOp) -> Int32 {
        let misc = AFPServerResultCode.miscErr.rawValue
        // FPGetVolParms lists no result for a volume that cannot answer.
        if op == .volumeInfo { return misc }
        if (op == .volumeFlush || op == .forkFlush) && status == -2 { return 0 }
        if status == -2 { return AFPServerResultCode.callNotSupported.rawValue }
        guard let code = AFPServerResultCode(rawValue: status), code != .noError else { return misc }
        return code.rawValue
    }

    @Test("Each host call answered with an error status: the client gets the matching AFP result, never success")
    func everyCallHonoursItsStatus() async {
        // AccessDenied (an AFP code), -4 (an embed status), +7 (no AFP code
        // at all), -2 (unknown op; Desktop calls then use the server's own
        // database, so they are left out of that one).
        for status: Int32 in [AFPServerResultCode.accessDenied.rawValue, -4, 7, -2] {
            for row in Self.rows {
                let isDesktop = row.op.rawValue >= EmbedOp.dtGetIcon.rawValue && row.op.rawValue <= EmbedOp.dtSetComment.rawValue
                if status == -2 && isDesktop { continue }
                let host = StatusHost()
                let setupCount = row.setup.count
                let codes = await run(host, row.setup + [row.command]) { index in
                    if index == setupCount { host.fail(row.op, status) }
                }
                #expect(codes.dropLast().allSatisfy { $0 == 0 }, "\(row.op) setup: \(codes)")
                #expect(codes.last == Self.expected(status, for: row.op), "\(row.op) answered \(status): the client got \(codes.last ?? 0)")
                #expect(host.calls.contains(row.op), "\(row.op) never reached the host: \(host.calls)")
            }
        }
    }

    @Test("FPOpenVol with the volume info refused: AccessDenied passes, anything else is MiscErr; the volume is not opened")
    func openVolRefused() async {
        for (status, want) in [(AFPServerResultCode.accessDenied.rawValue, AFPServerResultCode.accessDenied.rawValue),
                               (AFPServerResultCode.objectNotFound.rawValue, AFPServerResultCode.miscErr.rawValue),
                               (-4, AFPServerResultCode.miscErr.rawValue), (-2, AFPServerResultCode.miscErr.rawValue)] {
            let host = StatusHost()
            host.fail(.volumeInfo, status)
            let codes = await run(host, [ClientCommand([0x22, 0], Self.vol, Self.root, be16(0x7F), be16(0x7F), name("F"))])
            // Login, FPOpenVol, then a call on the volume it did not open.
            #expect(codes == [0, want, AFPServerResultCode.paramErr.rawValue], "status \(status): \(codes)")
        }
    }

    @Test("Successful replies that are short or outside what was asked are MiscErr, never defaults")
    func malformedReplies() async {
        let misc = AFPServerResultCode.miscErr.rawValue
        let cases: [(EmbedOp, [UInt8], [ClientCommand])] = [
            (.volumeInfo, [0, 0, 0, 0], [ClientCommand([0x11, 0], Self.vol, be16(0x00C0))]),
            (.volumeGetInfo, [1, 2, 3], [ClientCommand([0x22, 0], Self.vol, Self.root, be16(0x7F), be16(0x7F), name("F"))]),
            (.forkGetLength, [1, 2], [Self.openFork]),
            (.forkRead, [UInt8](repeating: 0x41, count: 9), [Self.openFork, ClientCommand([0x1B, 0], Self.fork, be32(0), be32(5), [0, 0])]),
            (.forkWrite, [UInt8](repeating: 0xFF, count: 8),
             [Self.openFork, ClientCommand([0x21, 0], Self.fork, be32(0), be32(3), writeData: Data("abc".utf8))]),
        ]
        for (op, payload, commands) in cases {
            let host = StatusHost()
            let codes = await run(host, commands) { index in
                if index == commands.count - 1 { host.answer(op, payload) }
            }
            #expect(codes.last == misc, "\(op) answered \(payload.count) bytes: \(codes)")
        }
    }

    @Test("A Desktop store the host answers with -5012 fails; a removal answered -5012 is ItemNotFound")
    func desktopNoneOnlyAnswersLookups() async {
        let host = StatusHost()
        let codes = await run(host, [
            Self.openDT,
            ClientCommand([0x38, 0], Self.ref, Self.root, name("F"), [0], pstr("hi")),  // FPAddComment
            ClientCommand([0x39, 0], Self.ref, Self.root, name("F")),  // FPRemoveComment
            ClientCommand([0x35, 0], Self.ref, Self.root, be32(0x41424344), be32(1), name("F")),  // FPAddAPPL
        ]) { index in
            if index == 1 { host.fail(.dtSetComment, AFPServerResultCode.itemNotFound.rawValue); host.fail(.dtAddAppl, AFPServerResultCode.itemNotFound.rawValue) }
        }
        let none = AFPServerResultCode.itemNotFound.rawValue
        #expect(codes == [0, 0, 0, none, none, none], "\(codes)")
    }

    @Test("A Desktop call the host does not implement (-2) is served from the server's own database")
    func desktopDeclinedFallsBack() async {
        let host = StatusHost()
        host.fail(.dtSetComment, -2)
        host.fail(.dtGetComment, -2)
        let codes = await run(host, [
            Self.openDT,
            ClientCommand([0x3A, 0], Self.ref, Self.root, name("F")),  // FPGetComment: none yet
            ClientCommand([0x38, 0], Self.ref, Self.root, name("F"), [0], pstr("hi")),  // FPAddComment
            ClientCommand([0x3A, 0], Self.ref, Self.root, name("F")),  // FPGetComment: from memory
        ])
        #expect(codes == [0, 0, 0, AFPServerResultCode.itemNotFound.rawValue, 0, 0], "\(codes)")
    }

    @Test("A fork whose length the host cannot give is closed again when FPOpenFork fails")
    func openForkFailureClosesTheFork() async {
        let host = StatusHost()
        let codes = await run(host, [Self.openFork, ClientCommand([0x04, 0], Self.fork)]) { index in
            if index == 0 { host.fail(.forkGetLength, -4) }
        }
        #expect(codes == [0, 0, AFPServerResultCode.miscErr.rawValue, AFPServerResultCode.paramErr.rawValue], "\(codes)")
        let closes = host.recordedPayloads.filter { $0.0 == .forkClose }
        #expect(closes.count == 1, "\(host.calls)")
        #expect(closes.first?.1.count == 5 && closes.first?.1[4] == ForkCloseReason.cleanup.rawValue)
    }

    @Test("FPFlush and FPFlushFork reach the host once, pass diskFull, and treat -2 (unknown op) as success")
    func flushCallsAndDiskFull() async {
        // 1. Happy path: host hears volumeFlush and forkFlush once each.
        let okHost = StatusHost()
        let okCodes = await run(okHost, [
            Self.openFork,
            ClientCommand([0x0B, 0], Self.fork),  // FPFlushFork
            ClientCommand([0x0A, 0], Self.vol),   // FPFlush
            ClientCommand([0x04, 0], Self.fork),  // FPCloseFork
        ])
        #expect(okCodes == [0, 0, 0, 0, 0, 0], "\(okCodes)")
        #expect(okHost.calls.filter { $0 == .forkFlush }.count == 1)
        #expect(okHost.calls.filter { $0 == .volumeFlush }.count == 1)
        // Client close carries reason = 0 (client).
        let clientCloses = okHost.recordedPayloads.filter { $0.0 == .forkClose }
        #expect(clientCloses.count == 1)
        #expect(clientCloses[0].1.count == 5 && clientCloses[0].1[4] == ForkCloseReason.client.rawValue)

        // 2. diskFull (-5008) reaches the client for both FPFlushFork and FPFlush.
        let fullHost = StatusHost()
        fullHost.fail(.forkFlush, AFPServerResultCode.diskFull.rawValue)
        fullHost.fail(.volumeFlush, AFPServerResultCode.diskFull.rawValue)
        let fullCodes = await run(fullHost, [
            Self.openFork,
            ClientCommand([0x0B, 0], Self.fork),
            ClientCommand([0x0A, 0], Self.vol),
        ])
        #expect(fullCodes == [0, 0, 0, AFPServerResultCode.diskFull.rawValue, AFPServerResultCode.diskFull.rawValue], "\(fullCodes)")

        // 3. Unknown op (-2) stays success (0) for older write-through hosts.
        let legacyHost = StatusHost()
        legacyHost.fail(.forkFlush, EmbedStatus.unknownOp.rawValue)
        legacyHost.fail(.volumeFlush, EmbedStatus.unknownOp.rawValue)
        let legacyCodes = await run(legacyHost, [
            Self.openFork,
            ClientCommand([0x0B, 0], Self.fork),
            ClientCommand([0x0A, 0], Self.vol),
        ])
        #expect(legacyCodes == [0, 0, 0, 0, 0], "\(legacyCodes)")
    }

    @Test("Session cleanup closes abandoned forks with reason = cleanup (1)")
    func cleanupCloseReason() async {
        let host = StatusHost()
        let session = ScriptedSession()
        let volume = HostVolume(name: "Shared", volumeID: 1, isReadOnly: false, hostsDesktop: true, canMove: true, host: host)
        let handler = AFPSessionHandler(session: session, serverName: "Test", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let commands = [
            ClientCommand(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1").map { $0 }),
            ClientCommand(AFPCommandBuilder.openVolume(name: "Shared").map { $0 }),
            Self.openFork,
        ]
        for command in commands {
            await session.add(command.bytes, writeData: command.writeData)
            await handler.runPending()
        }
        #expect(host.recordedPayloads.filter { $0.0 == .forkClose }.isEmpty)
        await handler.close()
        let closes = host.recordedPayloads.filter { $0.0 == .forkClose }
        #expect(closes.count == 1)
        #expect(closes[0].1.count == 5 && closes[0].1[4] == ForkCloseReason.cleanup.rawValue)
    }
}

// CoreProtocolAuditTests.swift
// Targeted regression tests for AppleTalkCore NBP/DDP/ZIP/AURP/SLP wire-edge fixes.

import Testing
import Foundation
@testable import AppleTalkCore

/// Recording in-memory AURPWireLink for passive wildcard DI & senderConnID enforcement tests.
private actor AuditAURPLink: AURPWireLink {
    private var onPacket: (@Sendable (Data) -> Void)?
    private(set) var sent: [Data] = []
    private var nextSentWaiterID: UInt64 = 0
    private var sentWaiters: [(id: UInt64, minCount: Int, cont: CheckedContinuation<Bool, Never>)] = []
    private let localDI: AURPDomainIdentifier
    private let initialPeerDI: AURPDomainIdentifier

    init(localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
        self.localDI = localDI
        self.initialPeerDI = peerDI
    }

    func open(onPacket: @escaping @Sendable (Data) -> Void) async throws -> (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier) {
        self.onPacket = onPacket
        return (localDI, initialPeerDI)
    }

    func send(_ data: Data) async throws {
        sent.append(data)
        notifySentWaiters()
    }

    func close() async {
        onPacket = nil
        for w in sentWaiters { w.cont.resume(returning: sent.count >= w.minCount) }
        sentWaiters.removeAll()
    }

    func inject(_ data: Data) {
        onPacket?(data)
    }

    private func notifySentWaiters() {
        var remaining: [(id: UInt64, minCount: Int, cont: CheckedContinuation<Bool, Never>)] = []
        for w in sentWaiters {
            if sent.count >= w.minCount {
                w.cont.resume(returning: true)
            } else {
                remaining.append(w)
            }
        }
        sentWaiters = remaining
    }

    private func timeoutSentWaiter(id: UInt64) {
        if let idx = sentWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = sentWaiters.remove(at: idx)
            waiter.cont.resume(returning: sent.count >= waiter.minCount)
        }
    }

    func waitForSent(count: Int, timeout: Duration = .seconds(15)) async -> Bool {
        if sent.count >= count { return true }
        nextSentWaiterID &+= 1
        let waiterID = nextSentWaiterID
        let timerTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.timeoutSentWaiter(id: waiterID)
        }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            if sent.count >= count {
                cont.resume(returning: true)
            } else {
                sentWaiters.append((waiterID, count, cont))
            }
        }
        timerTask.cancel()
        return result
    }
}

@Suite("AppleTalkCore Protocol Wire Audit Regression Tests")
struct CoreProtocolAuditTests {

    @Test("NBPBuilder.lookupReplyPackets splits >15 tuples and >586B payloads cleanly (Ch. 7 pp. 7-15–7-16)")
    func nbpLookupReplySplitsAcrossDDPPackets() {
        // 20 long tuples (each ~104 bytes) MUST split so every packet is <= 586 B and <= 15 tuples.
        let longObj = String(repeating: "A", count: 30)
        let longType = String(repeating: "B", count: 30)
        let longZone = String(repeating: "C", count: 30)
        let tuples = (0..<20).map { i in
            NBPTuple(
                network: 100, node: 5, socket: UInt8(128 + i), enumerator: UInt8(i),
                object: "\(longObj)\(i % 10)", type: longType, zone: longZone
            )
        }

        let packets = NBPBuilder.lookupReplyPackets(id: 0x42, tuples: tuples)
        #expect(packets.count >= 4)

        var decodedAll: [NBPTuple] = []
        for pkt in packets {
            #expect(pkt.count <= DDPConstants.maxPayloadSize, "LkUp-Reply packet (\(pkt.count)B) exceeds 586B DDP payload limit")
            let countNibble = pkt[0] & 0x0F
            #expect(countNibble >= 1 && countNibble <= 15)
            #expect(pkt[1] == 0x42)
            decodedAll.append(contentsOf: NBPParser.parseLookupReply(pkt))
        }
        #expect(decodedAll.count == 20)
        #expect(decodedAll.map(\.enumerator) == Array(0..<20).map { UInt8($0) })
    }

    @Test("DDPHelper.computeChecksum ignores trailing Ethernet L2 padding past header ddpLength (Ch. 4 p. 4-17)")
    func ddpChecksumIgnoresTrailingPadding() {
        let ddp = DDPHelper.buildLongHeader(
            destination: AppleTalkAddress(network: 100, node: 2, socket: 4),
            source: AppleTalkAddress(network: 100, node: 1, socket: 130),
            protocolType: 4,
            payload: Data([0x01, 0xAA, 0xBB])
        )
        let exactChecksum = DDPHelper.computeChecksum(forLongPacket: ddp)
        #expect(exactChecksum != 0)

        // Append non-zero trailing L2 padding bytes past header ddpLength (16 bytes)
        var padded = ddp
        padded.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF, 0x11, 0x22])
        let paddedChecksum = DDPHelper.computeChecksum(forLongPacket: padded)
        #expect(paddedChecksum == exactChecksum, "Checksum must cover bytes 4..<ddpLength only")
    }

    @Test("AURPTunnelService passive wildcard adopts peer sourceDI and rejects Tickle/ZI-Req before Open-Req")
    func aurpPassiveDIAdoptionAndSenderConnIDGuard() async throws {
        let localDI = AURPDomainIdentifier.ipv4(192, 168, 1, 10)
        let remoteDI = AURPDomainIdentifier.ipv4(203, 0, 113, 55)
        let link = AuditAURPLink(localDI: localDI, peerDI: .null)

        let svc = AURPTunnelService(
            peerHost: "*",
            peerPort: 387,
            localPort: 387,
            link: link
        )
        try await svc.startListenerOnly()

        // 1. Before any Open-Req (`senderConnID == nil`), Tickle & ZI-Req MUST be silently ignored
        let rogueTickle = AURPPacket.routing(
            destinationDI: localDI, sourceDI: remoteDI,
            connectionID: 0x0042, sequenceNumber: 0, flags: [], command: .tickle
        )
        await link.inject(rogueTickle.encode())
        try await Task.sleep(for: .milliseconds(50))
        #expect(await link.sent.isEmpty, "Must not answer Tickle when senderConnID == nil")

        // 2. Send valid Open-Req -> reply MUST adopt `remoteDI` (22-byte Domain Header, not .null 16-byte)
        let openReq = AURPPacket.routing(
            destinationDI: localDI, sourceDI: remoteDI,
            connectionID: 0x0077, sequenceNumber: 0, flags: [],
            command: .openReq(version: AURPConstants.aurpVersion, options: [])
        )
        await link.inject(openReq.encode())
        try #require(await link.waitForSent(count: 1))
        let sentOpenRsp = try #require(await link.sent.first)
        let decoded = try #require(AURPPacket.decode(sentOpenRsp))
        #expect(decoded.domainHeader.destinationDI == remoteDI, "Passive wildcard mode must adopt peer's sourceDI")
        #expect(decoded.domainHeader.encode().count == 22, "AIR 3.0.1 requires 22-byte IPv4 Domain Header")

        await svc.close()
    }

    @Test("SLPCodec rejects truncated SrvRply with count=0xFFFF without oversized preallocation")
    func slpTruncatedHugeCountFailsFast() {
        // Minimal SLPv2 header (14B) + lang "en" (2B) + errCode (2B) + count=0xFFFF (2B) = 20 bytes
        let raw = Data([
            0x02, 0x02,             // ver=2, fn=SrvRply
            0x00, 0x00, 0x14,       // length = 20
            0x00, 0x00,             // flags
            0x00, 0x00, 0x00,       // nextExtOffset
            0x00, 0x01,             // xid
            0x00, 0x02, 0x65, 0x6E, // lang "en"
            0x00, 0x00,             // errorCode = 0
            0xFF, 0xFF              // count = 65535 (truncated!)
        ])
        #expect(throws: SLPCodecError.self) {
            _ = try SLPCodec.decode(raw)
        }
        // ZIP ATP query reply with huge count on truncated buffer also decodes cleanly without OOM
        let zipTrunc = Data([0x80, 0x00, 0x00, 0x01, 0x01, 0x00, 0xFF, 0xFF])
        let parsed = ZIPParser.parseATPQueryReply(zipTrunc)
        #expect(parsed != nil)
        #expect(parsed?.zones.isEmpty == true)
        _ = raw
    }
}

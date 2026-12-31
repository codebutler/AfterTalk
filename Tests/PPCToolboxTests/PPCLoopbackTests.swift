// PPCLoopbackTests.swift
// PPCToolboxTests
//
// End-to-end virtual AppleTalk loopback tests exercising `PPCClient` <-> `PPCResponder`
// over live `ADSPConnection` / `ADSPListener` / `AppleTalkNode` / `QueuedFrameDevice`:
// - NBP `PPCToolBox` discovery
// - `IPCListPorts` application enumeration
// - `PPCStart` Guest and Users & Groups DES challenge-response authentication
// - Remote Finder actions (`quit`, `restart`, `emptyTrash`, `getData`)
// - Live `GetAETE` (`'ascr'` / `'gdte'`) scripting dictionary retrieval & decoding
// - Graceful `PPCEnd` session termination

import Foundation
import Testing
import AppleTalkCore
@testable import PPCToolbox
#if !os(WASI)
import NIOCore
import NIOPosix
#endif

private typealias AEDesc = PPCToolbox.AEDesc
private typealias AppleEvent = PPCToolbox.AppleEvent

/// In-memory Ethernet switch linking two `AppleTalkNode` instances for deterministic ADSP loopback.
private final class PPCTestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []

    func node(_ lastOctet: UInt8) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0xAA, 0xCC, 0x00, 0x00, lastOctet]
        let device = QueuedFrameDevice { [weak self] frame in
            self?.forward(frame, from: mac)
        }
        lock.withLock { ports.append((mac, device)) }
        return AppleTalkNode(device: device, mac: mac)
    }

    private func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let dest = Array(frame.prefix(6))
        let multicast = (dest[0] & 0x01) != 0
        let targets = lock.withLock {
            ports.filter { $0.mac != source && (multicast || $0.mac == dest) }
        }
        for target in targets {
            target.device.deliver(frame)
        }
    }
}

private let fastLoopbackADSPConfig = ADSPConfiguration(
    probeInterval: .seconds(5),
    maxProbeRetries: 4,
    retransmitInterval: .milliseconds(50),
    openRetryInterval: .milliseconds(60),
    maxOpenRetries: 6,
    attentionRetransmitInterval: .milliseconds(50),
    forwardResetRetransmitInterval: .milliseconds(50),
    closeDrainTimeout: .seconds(1),
    receiveBufferSize: 16384,
    maxSendBufferSize: 16384,
    retransmitAdviceThreshold: 2
)

@Suite("PPC End-to-End ADSP Loopback", .timeLimit(.minutes(1)))
struct PPCLoopbackTests {
    @Test func discoverListAuthenticateSendEventsAndFetchDictionaryOverADSP() async throws {
        let lan = PPCTestSwitch()
        let macNode = lan.node(1)
        let clientNode = lan.node(2)
        defer {
            macNode.close()
            clientNode.close()
        }

        _ = try await macNode.start()
        _ = try await clientNode.start()

        let finderApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: true,
                port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
            ),
            dictionary: PPCBuiltinDictionaries.finder
        )
        let simpleTextApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: false,
                port: PPCPortRec(name: "SimpleText", kind: .creatorAndType(creator: "ttxt", type: "ep01"))
            ),
            dictionary: PPCBuiltinDictionaries.simpleText
        )
        let rejectingApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: false,
                port: PPCPortRec(name: "BusyApp", kind: .creatorAndType(creator: "BUSY", type: "ep01"))
            ),
            sessionRejectHandler: { _, _ in 0x1234_5678 }
        )

        let responder = try await PPCResponder.start(
            on: macNode,
            hostName: "Quadra 800",
            zone: "*",
            socket: 210,
            applications: [finderApp, simpleTextApp, rejectingApp],
            users: ["eric": "classic9"],
            allowGuest: true,
            configuration: fastLoopbackADSPConfig
        )
        defer {
            Task { await responder.stop() }
        }

        // 1. NBP discovery finds "Quadra 800:PPCToolBox@*"
        let hosts = try await PPCClient.discoverHosts(
            using: clientNode,
            zone: "*",
            timeout: .seconds(2),
            interval: .milliseconds(100)
        )
        let host = try #require(hosts.first)
        #expect(host.name == "Quadra 800")
        #expect(host.address.socket == 210)

        // 2. Two-message IPCListPorts ('LPRT' -> PortInfoRec[] -> 'LRSP' + count) lists all 3 apps,
        //    and a non-matching filter cleanly returns 0 ports (0-byte EOM + 'LRSP' count 0).
        let ports = try await PPCClient.listPorts(
            on: host.address,
            using: clientNode,
            configuration: fastLoopbackADSPConfig
        )
        try #require(ports.count == 3)
        #expect(ports[0].port.name == "Finder" && ports[0].authRequired)
        #expect(ports[1].port.name == "SimpleText" && !ports[1].authRequired)

        let emptyPorts = try await PPCClient.listPorts(
            on: host.address,
            using: clientNode,
            matchPort: PPCPortRec(name: "DoesNotExist", kind: .string("=")),
            configuration: fastLoopbackADSPConfig
        )
        #expect(emptyPorts.isEmpty)

        // 3. Guest session to SimpleText succeeds and can fetch SimpleText's 'aete' dictionary
        let guestSession = try await PPCClient.connect(
            to: host.address,
            port: ports[1].port,
            auth: .guest,
            using: clientNode,
            configuration: fastLoopbackADSPConfig
        )
        let simpleTextDicts = try await guestSession.fetchDictionary()
        #expect(simpleTextDicts == [PPCBuiltinDictionaries.simpleText])
        _ = try await guestSession.quit()
        await guestSession.end()

        // 4. Guest session to Finder (authRequired == true) is rejected with 'SREJ' code 6 (-932)
        await #expect(throws: PPCError.sessionRejected(code: PPCSessionRejectCode.guestNotAllowed.rawValue)) {
            _ = try await PPCClient.connect(
                to: host.address,
                port: ports[0].port,
                auth: .guest,
                using: clientNode,
                configuration: fastLoopbackADSPConfig
            )
        }

        // 5. Unknown username is rejected with 'SREJ' code 3 (noUserNameErr -911)
        await #expect(throws: PPCError.sessionRejected(code: PPCSessionRejectCode.noUserName.rawValue)) {
            _ = try await PPCClient.connect(
                to: host.address,
                port: ports[0].port,
                auth: .registeredUser(username: "nobody", password: "classic9"),
                using: clientNode,
                configuration: fastLoopbackADSPConfig
            )
        }

        // 6. Wrong password for Finder is rejected with 'SREJ' code 4 (authFailErr -927)
        await #expect(throws: PPCError.sessionRejected(code: PPCSessionRejectCode.authFail.rawValue)) {
            _ = try await PPCClient.connect(
                to: host.address,
                port: ports[0].port,
                auth: .registeredUser(username: "eric", password: "wrongpw"),
                using: clientNode,
                configuration: fastLoopbackADSPConfig
            )
        }

        // 7. Application-level PPCReject(rejectInfo) returns 'UREJ' -> userRejected(rejectInfo)
        await #expect(throws: PPCError.userRejected(rejectInfo: 0x1234_5678)) {
            _ = try await PPCClient.connect(
                to: host.address,
                port: ports[2].port,
                auth: .guest,
                using: clientNode,
                configuration: fastLoopbackADSPConfig
            )
        }

        // 8. Valid Users & Groups DES authentication to Finder succeeds!
        let finderSession = try await PPCClient.connect(
            to: host.address,
            port: ports[0].port,
            auth: .registeredUser(username: "eric", password: "classic9"),
            using: clientNode,
            configuration: fastLoopbackADSPConfig
        )

        // Fetch live Finder 'aete' scripting dictionary over ADSP (Classic HighLevelEventMsg + wire 'aevt')
        let finderDicts = try await finderSession.fetchDictionary()
        #expect(finderDicts == [PPCBuiltinDictionaries.finder])
        let firstFinderDict = try #require(finderDicts.first)
        #expect(firstFinderDict.suites.count == 2)

        // Query Finder version via Core Suite Get Data ('core'/'getd')
        let versionDesc = try await finderSession.getData(of: .property("vers", of: .null))
        #expect(versionDesc == .text("9.2.2"))

        // Execute Finder Empty Trash, Sleep ('fndr'/'snoz'), and Restart actions
        let emptyReply = try await finderSession.emptyTrash()
        #expect(emptyReply?.errorNumber == 0)

        let sleepReply = try await finderSession.sleep()
        #expect(sleepReply?.errorNumber == 0)

        let restartReply = try await finderSession.restart()
        #expect(restartReply?.errorNumber == 0)

        await finderSession.end()

        // Verify the responder observed all expected Apple Events on the wire
        let logged = await responder.receivedEvents
        let eventPairs = logged.map { "\($0.appName):\($0.event.eventClass)/\($0.event.eventID)" }
        #expect(eventPairs.contains("SimpleText:ascr/gdte"))
        #expect(eventPairs.contains("SimpleText:aevt/quit"))
        #expect(eventPairs.contains("Finder:ascr/gdte"))
        #expect(eventPairs.contains("Finder:core/getd"))
        #expect(eventPairs.contains("Finder:fndr/empt"))
        #expect(eventPairs.contains("Finder:fndr/snoz"))
        #expect(eventPairs.contains("Finder:fndr/rest"))
    }

    #if !os(WASI)
    @Test func eppcTCP3031LoopbackVerifiesSymmetricHandshakeCOBSTrailersGuestRejectionAndChainedMAC() async throws {
        let finderApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: true,
                port: PPCPortRec(name: "Finder", kind: .creatorAndType(creator: "MACS", type: "ep01"))
            ),
            dictionary: PPCBuiltinDictionaries.finder
        )
        let simpleTextApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: false, // Even when authRequired == false, TCP 3031 rejects Guest!
                port: PPCPortRec(name: "SimpleText", kind: .creatorAndType(creator: "ttxt", type: "ep01"))
            ),
            dictionary: PPCBuiltinDictionaries.simpleText
        )
        let busyApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: true,
                port: PPCPortRec(name: "BusyApp", kind: .creatorAndType(creator: "BUSY", type: "ep01"))
            ),
            sessionRejectHandler: { _, _ in 0x0000_0042 }
        )

        let responder = try await EPPCResponder.start(
            host: "127.0.0.1",
            port: 0,
            applications: [finderApp, simpleTextApp, busyApp],
            users: ["eric": "macos922"]
        )

        do {
        let port = responder.boundPort
        #expect(port > 0)

        // 1. Two-message IPCListPorts over TCP 3031 (symmetric 'PPCT' + COBS-ZPE + 20B zero trailers)
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            let listed = try await client.listPorts()
            await client.close()
            try #require(listed.count == 3)
            #expect(listed[0].port.name == "Finder")
            #expect(listed[1].port.name == "SimpleText")
        }

        // 2. Empty filtered IPCListPorts returns [] with 20-byte zero trailer + 'LRSP' count 0
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            let empty = try await client.listPorts(matchPort: PPCPortRec(name: "Nope", kind: .string("=")))
            await client.close()
            #expect(empty.isEmpty)
        }

        // 3. Guest session over TCP 3031 MUST be rejected with 'SREJ' code 6 (-932), even on SimpleText!
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            await #expect(throws: PPCError.sessionRejected(code: PPCSessionRejectCode.guestNotAllowed.rawValue)) {
                try await client.startSession(targetPort: simpleTextApp.portInfo.port, auth: .guest)
            }
            await client.close()
        }

        // 4. Wrong password rejected with 'SREJ' code 4 (authFailErr -927)
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            await #expect(throws: PPCError.sessionRejected(code: PPCSessionRejectCode.authFail.rawValue)) {
                try await client.startSession(
                    targetPort: finderApp.portInfo.port,
                    auth: .registeredUser(username: "eric", password: "wrong")
                )
            }
            await client.close()
        }

        // 5. Application-level PPCReject returns 'UREJ' -> userRejected(rejectInfo: 0x42)
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            await #expect(throws: PPCError.userRejected(rejectInfo: 0x42)) {
                try await client.startSession(
                    targetPort: busyApp.portInfo.port,
                    auth: .registeredUser(username: "eric", password: "macos922")
                )
            }
            await client.close()
        }

        // 6. Authenticated TCP 3031 session: Mac OS 9 16-byte-inner PBKDF2 + DES + multi-event chained MAC!
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            try await client.startSession(
                targetPort: finderApp.portInfo.port,
                auth: .registeredUser(username: "eric", password: "macos922")
            )

            // Event 1: GetAETE (MAC_1 chained from MAC_0 = 20 zero bytes)
            let aeteReply = try await client.sendAppleEvent(.getAETE(), expectReply: true, throwOnReplyError: true)
            let dicts = try AETEDecoder.decodeFromReply(try #require(aeteReply))
            #expect(dicts == [PPCBuiltinDictionaries.finder])

            // Event 2: Get Data version (MAC_2 chained from MAC_1)
            let versReply = try await client.sendAppleEvent(
                .getData(of: .property("vers", of: .null)),
                expectReply: true,
                throwOnReplyError: true
            )
            #expect(versReply?.directObject == .text("9.2.2"))

            // Event 3: Classic Finder Sleep 'fndr'/'snoz' (MAC_3 chained from MAC_2)
            let sleepReply = try await client.sendAppleEvent(.sleep(), expectReply: true, throwOnReplyError: true)
            #expect(sleepReply?.errorNumber == 0)

            // Event 4: Finder Restart 'fndr'/'rest' (MAC_4 chained from MAC_3)
            let restartReply = try await client.sendAppleEvent(.restart(), expectReply: true, throwOnReplyError: true)
            #expect(restartReply?.errorNumber == 0)
            await client.close()
        }

        // Verify authentic 12-byte PPC block headers observed by EPPCResponder (blockCreator=eventClass, blockType=eventID, userData=0)
        let headers = await responder.receivedBlockHeaders
        try #require(headers.count == 4)
        #expect(headers[0].creator == "ascr" && headers[0].type == "gdte" && headers[0].userData == 0)
        #expect(headers[1].creator == "core" && headers[1].type == "getd" && headers[1].userData == 0)
        #expect(headers[2].creator == "fndr" && headers[2].type == "snoz" && headers[2].userData == 0)
        #expect(headers[3].creator == "fndr" && headers[3].type == "rest" && headers[3].userData == 0)
        await responder.stop()
        } catch {
            await responder.stop()
            throw error
        }
    }

    @Test("Mac OS 9.2.2 regression: reject '=' wildcard on SREQ, resolve ppcByString port, and attach 'timo' reply attr")
    func eppcRejectsWildcardPortAndResolvesExactPortWithTimoAttr() async throws {
        // Real Mac OS 9.2.2 advertises Finder with portKindSelector=2 (ppcByString) "MACSep01".
        let finderApp = PPCVirtualApplication(
            portInfo: PortInfoRec(
                authRequired: true,
                port: PPCPortRec(name: "Finder", kind: .string("MACSep01"))
            ),
            dictionary: PPCBuiltinDictionaries.finder
        )

        let responder = try await EPPCResponder.start(
            host: "127.0.0.1",
            port: 0,
            applications: [finderApp],
            users: ["testuser": "afttest1"]
        )
        let port = responder.boundPort

        do {
        // 1. Wildcard portTypeStr="=" on 'SREQ' must be rejected with 'SREJ' code 2 (destPortErr -906),
        //    matching Mac OS 9.2.2 `nlib -20987` `FUN_10008518` (`04-ppc-eppc.md` §2.4).
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            do {
                try await client.startSession(
                    targetPort: PPCPortRec(name: "Finder", kind: .string("=")),
                    auth: .registeredUser(username: "testuser", password: "afttest1")
                )
                Issue.record("Expected wildcard '=' on 'SREQ' to fail with destPortNotFound (-906)")
            } catch PPCError.sessionRejected(let code) {
                #expect(code == PPCSessionRejectCode.destPortNotFound.rawValue)
            }
            await client.close()
        }

        // 2. EPPCClient.resolvePort performs dedicated 'LPRT' lookup and returns exact ppcByString "MACSep01".
        let resolved = try await EPPCClient.resolvePort(named: "Finder", host: "127.0.0.1", port: port)
        #expect(resolved == PPCPortRec(name: "Finder", kind: .string("MACSep01")))

        // 3. Starting a session with the resolved port succeeds and sendAppleEvent(..., expectReply: true)
        //    attaches 'timo' (keyTimeoutAttr = 3600 ticks) required by Mac OS 9.2.2 `PACK 8 AevtMgr` `FUN_000047fe`.
        do {
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            try await client.startSession(
                targetPort: resolved,
                auth: .registeredUser(username: "testuser", password: "afttest1")
            )
            let reply = try await client.sendAppleEvent(.getAETE(), expectReply: true, throwOnReplyError: true)
            await client.close()
            let dicts = try AETEDecoder.decodeFromReply(try #require(reply))
            #expect(dicts == [PPCBuiltinDictionaries.finder])
        }

        let received = await responder.receivedEvents
        let firstReceived = try #require(received.first)
        #expect(received.count == 1)
        let timoAttr = firstReceived.event.attributes.first { $0.keyword == AEConstants.keyTimeoutAttr }
        #expect(timoAttr?.value == .int32(3600))
        await responder.stop()
        } catch {
            await responder.stop()
            throw error
        }
    }

    @Test("Mac OS X 10.4.6 Tiger AEServer regression: accept pre-SAPT COBS-ZPE frames without 20-byte zero trailer")
    func eppcAcceptsMacOSXAEServerZeroTrailerListPorts() async throws {
        // Real Mac OS X 10.4.6 Tiger AE.framework AEServer keeps fUseHMAC == 0 until after 'SAPT',
        // so IPCListPorts returns 6 * 74 = 444 B PortInfoRec[] and 6 B 'LRSP' with NO 20-byte trailer.
        let tigerPorts: [PortInfoRec] = [
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "Terminal", kind: .string("?uid=501&pid=375"))),
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "Finder", kind: .string("?uid=501&pid=155"))),
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "SystemUIServer", kind: .string("?uid=501&pid=152"))),
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "Dock", kind: .string("?uid=501&pid=151"))),
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "loginwindow", kind: .string("?uid=501&pid=71"))),
            PortInfoRec(authRequired: true, port: PPCPortRec(name: "ARDAgent", kind: .string("?uid=0&pid=206"))),
        ]

        final class MockTigerAEServerHandler: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            typealias OutboundOut = ByteBuffer

            let ports: [PortInfoRec]
            var buf = Data()
            var didHandshake = false

            init(ports: [PortInfoRec]) { self.ports = ports }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var bb = unwrapInboundIn(data)
                if let bytes = bb.readBytes(length: bb.readableBytes) {
                    buf.append(contentsOf: bytes)
                }
                if !didHandshake, buf.count >= EPPCHandshake.wireSize {
                    didHandshake = true
                    buf.removeFirst(EPPCHandshake.wireSize)
                    var out = context.channel.allocator.buffer(capacity: 12)
                    out.writeBytes(EPPCHandshake.macOS9.encode())
                    context.writeAndFlush(wrapOutboundOut(out), promise: nil)
                }
                if didHandshake, let zeroIdx = buf.firstIndex(of: 0x00) {
                    buf.removeSubrange(buf.startIndex...zeroIdx)
                    // Emit PortInfoRec[] (444 B, NO 20-byte zero trailer) + 'LRSP' (6 B, NO 20-byte trailer)
                    let portBytes = PPCControlMessage.encodePortInfoList(ports)
                    let lrspBytes = PPCControlMessage.listPortsResponse(actualCount: UInt16(ports.count)).encode()
                    let frame1 = COBSZPE.encodeFrame(portBytes)
                    let frame2 = COBSZPE.encodeFrame(lrspBytes)
                    var out = context.channel.allocator.buffer(capacity: frame1.count + frame2.count)
                    out.writeBytes(frame1)
                    out.writeBytes(frame2)
                    context.writeAndFlush(wrapOutboundOut(out), promise: nil)
                }
            }
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let serverChannel = try await ServerBootstrap(group: group)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandler(MockTigerAEServerHandler(ports: tigerPorts))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()

        do {
            let port = UInt16(try #require(serverChannel.localAddress?.port))
            let client = try await EPPCClient.connect(host: "127.0.0.1", port: port)
            let listed = try await client.listPorts()
            await client.close()
            try #require(listed.count == 6)
            #expect(listed.map(\.port.name) == ["Terminal", "Finder", "SystemUIServer", "Dock", "loginwindow", "ARDAgent"])
            try? await serverChannel.close().get()
            try? await group.shutdownGracefully()
        } catch {
            try? await serverChannel.close().get()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    @Test("EPPCInboundQueue preserves strict FIFO order when channelInactive immediately follows channelRead")
    func eppcInboundQueuePreservesChunksBeforeImmediateEOF() async throws {
        // Simulates a responder flushing reply chunks and closing the TCP socket in the same
        // NIO EventLoop tick (e.g. 'LRSP', 'SREJ', 'UREJ' followed immediately by TCP FIN).
        for iteration in 0..<200 {
            let queue = EPPCInboundQueue()
            let first = Data("chunk-1-\(iteration)".utf8)
            let second = Data("chunk-2-\(iteration)".utf8)
            queue.push(first)
            queue.push(second)
            queue.finish()

            #expect(try await queue.next() == first)
            #expect(try await queue.next() == second)
            #expect(try await queue.next() == nil)
        }
    }

    @Test("EPPCClient.connect(stream:) executes full handshake, LPRT, PBKDF2-DES auth, and AppleEvent over custom EPPCByteStream")
    func eppcCustomByteStreamFullRoundTrip() async throws {
        // Exercises the exact transport-agnostic `EPPCByteStream` path used by browser WASI
        // (`WASIEPPCByteStream`) against a live `EPPCResponder` on loopback TCP.
        let finderPort = PPCPortRec(name: "Finder", kind: .string("MACSep01"))
        let finderApp = PPCVirtualApplication(
            portInfo: PortInfoRec(authRequired: true, port: finderPort),
            dictionary: PPCBuiltinDictionaries.finder
        ) { event in
            AppleEvent.reply(
                to: event,
                directObject: .text("Finder 9.2.2 via custom EPPCByteStream")
            )
        }
        let responder = try await EPPCResponder.start(
            host: "127.0.0.1",
            port: 0,
            applications: [finderApp],
            users: ["admin": "secret"]
        )
        let port = responder.boundPort
        defer { Task { await responder.stop() } }

        // Resolve exact port via custom `streamFactory` (matching `WASIEPPCByteStream`)
        let resolved = try await EPPCClient.resolvePort(named: "Finder") {
            try await EPPCClient.openStream(host: "127.0.0.1", port: port)
        }
        #expect(resolved == finderPort)

        // Open a second custom stream for authenticated AppleEvent execution
        let stream = try await EPPCClient.openStream(host: "127.0.0.1", port: port)
        let client = try await EPPCClient.connect(stream: stream)
        defer { Task { await client.close() } }

        try await client.startSession(
            targetPort: resolved,
            auth: .registeredUser(username: "admin", password: "secret")
        )
        let reply = try await client.sendAppleEvent(.openApplication(), expectReply: true, throwOnReplyError: true)
        #expect(reply?.directObject == .text("Finder 9.2.2 via custom EPPCByteStream"))
    }

    /// Accepts writes and never answers until it is closed.
    private final class SilentEPPCStream: EPPCByteStream {
        private let queue = EPPCInboundQueue()
        func write(_ data: Data) async throws {}
        func read() async throws -> Data? { try await queue.next() }
        func close() async { queue.finish() }
    }

    @Test("A peer that accepts the connection and stays silent times out")
    func eppcSilentPeerTimesOut() async throws {
        await #expect {
            _ = try await EPPCClient.connect(stream: SilentEPPCStream(), phaseTimeout: .milliseconds(100))
        } throws: { error in
            if case PPCError.timedOut = error { return true }
            return false
        }
    }

    @Test("EPPCFrameReader and EPPCInboundQueue limit how much a peer can make them hold")
    func eppcBuffersAreBounded() async throws {
        var reader = EPPCFrameReader()
        // One byte at a time: with the delimiter search restarting from the beginning this takes minutes.
        let started = ContinuousClock.now
        for _ in 0..<200_000 {
            try reader.append(Data([0x01]))
            #expect(reader.takeFrame() == nil)
        }
        #expect(ContinuousClock.now - started < .seconds(30))
        try reader.append(Data([0x02, 0x00, 0x03]))
        #expect(reader.takeFrame()?.count == 200_001)
        #expect(reader.takeExact(1) == Data([0x03]))

        let half = Data(repeating: 0x01, count: PPCConstants.maxInboundMessageBytes / 2 + 1)
        try reader.append(half)
        #expect(throws: PPCError.self) { try reader.append(half) }

        let queue = EPPCInboundQueue()
        queue.push(half)
        queue.push(half)
        #expect(try await queue.next()?.count == half.count)
        await #expect(throws: PPCError.self) { _ = try await queue.next() }
    }
    #endif
}

// EPPCResponder.swift
// PPCToolbox
//
// A stand-in for a Mac that answers Program Linking over TCP (`eppc://`, port 3031).
//
// Authoritative references:
// - Mac OS 9.2.2 `System` -> `nlib` ID `-20987` (`PPCToolbox` PEF):
//   `FUN_10006b54`/`6e7c` symmetric `'PPCT'` handshake, `FUN_10008d70`/`8e80` two-message
//   `'LPRT'`/`'LRSP'`, `FUN_10008518`/`87ec`/`89ac`/`8a6c` `'SREJ'` codes `1..7` & TCP guest
//   rejection (`6` = `-932`), `FUN_10007670`/`76a4` `'SAPT'`/`'UREJ'`, `FUN_10009044`/`9304`
//   12-byte `PPCWrite`/`PPCRead`, `FUN_100029fc`/`2c9c`/`2df0` 20-byte COBS-ZPE trailer +
//   chained Mac OS 9 16-byte-inner HMAC-SHA1 (`FUN_1000c41c @ 0x1000c4a0`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
import NIOCore
import NIOPosix
#endif
import AppleTalkCore
import Utilities

// MARK: - Mac OS 9.2.2 EPPC Responder (TCP Port 3031, Non-WASI)

#if !os(WASI)

/// Answers `eppc://` connections like a Mac with Mac OS 9.2.2, for tests and demos.
///
/// Follows Mac OS 9.2.2 `System` -> `nlib -20987 PPCToolbox`:
/// - Symmetric 12-byte `'PPCT'` handshake (`'PPCT' + BE32(0) + BE32(0)`, `FUN_10006e7c`/`6b54`).
/// - COBS-ZPE `0x00`-delimited framing (`FUN_1000bf9c`/`c10c`) with mandatory 20-byte trailer on
///   every frame (20 zero bytes before `'SAPT'`, chained Mac OS 9 16-byte-inner HMAC-SHA1 after
///   `'SAPT'`, `FUN_100029fc`/`2c9c`/`2df0`).
/// - Two-message `'LPRT'` -> `PortInfoRec[]` -> `'LRSP'` port listing (`FUN_10008d70`/`8e80`).
/// - Unconditional Guest rejection over TCP 3031 with `'SREJ'` code `6` (`guestNotAllowedErr = -932`,
///   `FUN_100087ec @ 0x100088c8`).
/// - PBKDF2-HMAC-MacOS9 (16-byte inner digest quirk, `FUN_1000c41c @ 0x1000c4a0`) + DES challenge
///   response (`'ACNT'`/`'ARSP'`), `'SAPT'` (`'SAPT' + BE32(0)`), `'SREJ'` (`1..7`), and `'UREJ'`.
/// - 12-byte `PPCWrite`/`PPCRead` block framing + 36-byte `HighLevelEventMsg` + Classic wire `'aevt'`.
public actor EPPCResponder {
    /// Bound TCP port (e.g. ephemeral port when started with `port: 0` for loopback testing).
    public nonisolated let boundPort: UInt16

    private let serverChannel: any Channel
    private var applications: [PPCVirtualApplication]
    private var users: [String: String]
    private var activeClientTasks: [UUID: Task<Void, Never>] = [:]
    private var activeChannels: [UUID: any Channel] = [:]
    private var isStopped = false
    /// Log of all Apple Events received across TCP 3031 sessions (for test assertions).
    public private(set) var receivedEvents: [(appName: String, event: AppleEvent)] = []
    /// Log of raw 12-byte PPC block headers observed on the wire (for test assertions).
    public private(set) var receivedBlockHeaders: [(creator: AEFourCC, type: AEFourCC, userData: UInt32)] = []

    /// Start a new Mac OS 9.2.2 `eppc://` TCP responder bound to `host:port` (pass `port: 0`
    /// to bind an ephemeral loopback port for tests).
    public static func start(
        host: String = "127.0.0.1",
        port: UInt16 = PPCConstants.defaultEPPCPort,
        applications: [PPCVirtualApplication],
        users: [String: String] = [:]
    ) async throws -> EPPCResponder {
        let group = NIOSingletons.posixEventLoopGroup
        let box = EPPCResponderBox()

        do {
            let bootstrap = ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 32)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { childChannel in
                    let queue = EPPCInboundQueue()
                    return childChannel.pipeline.addHandler(EPPCByteCollectorHandler(queue: queue)).map {
                        Task {
                            if let responder = await box.get() {
                                await responder.spawnConnection(channel: childChannel, queue: queue)
                            } else {
                                queue.finish()
                                childChannel.close(promise: nil)
                            }
                        }
                    }
                }

            let serverChannel = try await bootstrap.bind(host: host, port: Int(port)).get()
            let actualPort = UInt16(serverChannel.localAddress?.port ?? Int(port))
            let responder = EPPCResponder(
                boundPort: actualPort,
                serverChannel: serverChannel,
                applications: applications,
                users: users
            )
            await box.set(responder)
            return responder
        } catch {
            await box.fail()
            throw error
        }
    }

    private init(
        boundPort: UInt16,
        serverChannel: any Channel,
        applications: [PPCVirtualApplication],
        users: [String: String]
    ) {
        self.boundPort = boundPort
        self.serverChannel = serverChannel
        self.applications = applications
        self.users = users
    }

    /// Stop accepting connections, close active sessions, and await session teardown.
    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        let tasks = Array(activeClientTasks.values)
        let channels = Array(activeChannels.values)
        activeClientTasks.removeAll()
        activeChannels.removeAll()
        for task in tasks {
            task.cancel()
        }
        for ch in channels {
            if ch.isActive {
                try? await ch.close().get()
            }
        }
        if serverChannel.isActive {
            try? await serverChannel.close().get()
        }
        for task in tasks {
            await task.value
        }
    }

    private func spawnConnection(channel: any Channel, queue: EPPCInboundQueue) {
        guard !isStopped else {
            queue.finish()
            channel.close(promise: nil)
            return
        }
        let taskID = UUID()
        activeChannels[taskID] = channel
        let task = Task<Void, Never> { [weak self] in
            await self?.handleConnection(channel: channel, queue: queue, taskID: taskID)
        }
        activeClientTasks[taskID] = task
    }

    private func removeClientTask(id: UUID) {
        activeClientTasks.removeValue(forKey: id)
        activeChannels.removeValue(forKey: id)
    }

    private func recordEvent(appName: String, event: AppleEvent, block: PPCMessageBlock) {
        receivedEvents.append((appName: appName, event: event))
        receivedBlockHeaders.append((creator: block.blockCreator, type: block.blockType, userData: block.userData))
    }

    private func matchingPorts(template: PPCPortRec, startIndex: UInt16, requestCount: UInt16) -> [PortInfoRec] {
        let matched = applications.map(\.portInfo).filter { $0.port.matches(template: template) }
        let start = Int(startIndex)
        guard start < matched.count else { return [] }
        let end = min(matched.count, start + Int(requestCount))
        return Array(matched[start..<end])
    }

    /// Exact `PPCPortRec` lookup matching Classic Mac OS `PPCStart` (`'SREQ'`,
    /// `nlib -20987` `FUN_10008518`/`FUN_100087ec`, `04-ppc-eppc.md` §2.4).
    ///
    /// Classic Mac OS does NOT accept wildcard `"="` on `'SREQ'` (wildcards are valid only in
    /// `IPCListPorts` `'LPRT'`), rejecting mismatched `(name, portKindSelector, union)` with
    /// `'SREJ'` code `2` (`destPortErr = -906`).
    private func findApplication(matching port: PPCPortRec) -> PPCVirtualApplication? {
        applications.first { $0.portInfo.port == port }
    }

    private func passwordForUser(_ username: String) -> String? {
        if let exact = users[username] { return exact }
        return users.first { $0.key.lowercased() == username.lowercased() }?.value
    }

    private func handleConnection(channel: any Channel, queue: EPPCInboundQueue, taskID: UUID) async {
        let conn = EPPCServerConnection(channel: channel, queue: queue)
        await runConnection(conn)
        await conn.close()
        removeClientTask(id: taskID)
    }

    private func runConnection(_ conn: EPPCServerConnection) async {

        // 1. Symmetric 12-byte 'PPCT' handshake (`nlib -20987` `FUN_10006e7c`/`6b54`).
        do {
            let local = EPPCHandshake.macOS9
            try await conn.writeRaw(local.encode())
            let peerBytes = try await conn.readExact(EPPCHandshake.wireSize)
            let peer = try EPPCHandshake.decode(peerBytes)
            guard local.negotiate(with: peer) != nil else {
                return
            }
        } catch {
            return
        }

        // 2. First COBS-ZPE control message ('LPRT' or 'SREQ'), carrying 20 zero trailer bytes.
        guard let firstFrame = try? await conn.receiveCOBSFrame(),
              let firstMsg = try? PPCControlMessage.decode(firstFrame) else {
            return
        }

        switch firstMsg {
        case .listPorts(let startIndex, let reqCount, let matchPort, _):
            let ports = matchingPorts(template: matchPort, startIndex: startIndex, requestCount: reqCount)
            // Message 1: PortInfoRec[] + 20 zero trailer bytes.
            try? await conn.sendCOBSFrame(PPCControlMessage.encodePortInfoList(ports))
            // Message 2: 6-byte 'LRSP' + BE16 actualCount + 20 zero trailer bytes.
            try? await conn.sendCOBSFrame(
                PPCControlMessage.listPortsResponse(actualCount: UInt16(ports.count)).encode()
            )

        case .sessionStart(let userData, let srcPort, let dstPort, _, let userName):
            guard let targetApp = findApplication(matching: dstPort) else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.destPortNotFound.rawValue).encode()
                )
                return
            }

            // Mac OS 9.2.2 `nlib -20987` `FUN_100087ec @ 0x100088c8`:
            // Guest access is UNCONDITIONALLY rejected over TCP/IP (`eppc://`) with 'SREJ' code 6
            // (`guestNotAllowedErr = -932`), regardless of per-port authRequired!
            if userName.isEmpty {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.guestNotAllowed.rawValue).encode()
                )
                return
            }

            guard let storedPassword = passwordForUser(userName) else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.noUserName.rawValue).encode()
                )
                return
            }

            let challenge = PPCCrypto.randomChallenge()
            try? await conn.sendCOBSFrame(PPCControlMessage.authContinue(challenge: challenge).encode())

            guard let authReplyData = try? await conn.receiveCOBSFrame(),
                  let authReply = try? PPCControlMessage.decode(authReplyData),
                  case .authResponse(let clientEncrypted) = authReply else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.authFail.rawValue).encode()
                )
                return
            }

            guard let (expectedResponse, derivedKey) = try? PPCCrypto.eppcV0Auth(
                challenge: challenge,
                password: storedPassword
            ), constantTimeEqual(clientEncrypted, expectedResponse) else {
                try? await conn.sendCOBSFrame(
                    PPCControlMessage.sessionReject(code: PPCSessionRejectCode.authFail.rawValue).encode()
                )
                return
            }

            // Optional application-level PPCReject(rejectInfo) -> 'UREJ'.
            if let rejectHandler = targetApp.sessionRejectHandler,
               let rejectInfo = await rejectHandler(srcPort, userData) {
                try? await conn.sendCOBSFrame(PPCControlMessage.userReject(rejectInfo: rejectInfo).encode())
                return
            }

            // Send 'SAPT' + BE32(0) + 20 zero trailer bytes BEFORE activating chained HMAC
            // (`nlib -20987` `FUN_10002c9c @ 0x10002d74`).
            try? await conn.sendCOBSFrame(PPCControlMessage.sessionAccept.encode())
            await conn.activateChainedHMAC(sessionKey: derivedKey)

            // 3. Authenticated PPCWrite/PPCRead session loop until peer closes TCP socket or MAC fails.
            while !Task.isCancelled {
                guard let frame = try? await conn.receiveCOBSFrame() else {
                    return
                }
                guard let block = try? PPCMessageBlock.decode(frame, more: false) else {
                    return
                }
                guard let event = try? AEDescCodec.decodePPCAppleEventPayload(block.data) else {
                    continue
                }
                recordEvent(appName: targetApp.portInfo.port.name, event: event, block: block)

                let reply = await dispatchVirtualAppleEvent(event, to: targetApp)
                if let encodedReply = try? AEDescCodec.encodeClassicPPCAppleEvent(
                    reply,
                    postingOptions: PPCConstants.postingReceiverIDIsSessionID
                ) {
                    let replyBlock = PPCMessageBlock(
                        blockCreator: reply.eventClass,
                        blockType: reply.eventID,
                        userData: 0,
                        more: false,
                        data: encodedReply
                    )
                    try? await conn.sendCOBSFrame(replyBlock.encode())
                }
            }

        default:
            return
        }
    }
}

/// Lets the first connections wait until the ``EPPCResponder`` is there.
private actor EPPCResponderBox {
    private var responder: EPPCResponder?
    private var failed = false
    private var waiters: [CheckedContinuation<EPPCResponder?, Never>] = []

    func set(_ value: EPPCResponder) {
        responder = value
        let pending = waiters
        waiters.removeAll()
        for w in pending {
            w.resume(returning: value)
        }
    }

    func fail() {
        failed = true
        let pending = waiters
        waiters.removeAll()
        for w in pending {
            w.resume(returning: nil)
        }
    }

    func get() async -> EPPCResponder? {
        if let responder { return responder }
        if failed { return nil }
        return await withCheckedContinuation { cont in
            if let responder {
                cont.resume(returning: responder)
            } else if failed {
                cont.resume(returning: nil)
            } else {
                waiters.append(cont)
            }
        }
    }
}

/// Per-connection framing state for ``EPPCResponder`` (COBS-ZPE + mandatory 20-byte trailer
/// + post-`'SAPT'` chained Mac OS 9 HMAC-SHA1).
private actor EPPCServerConnection {
    private let channel: any Channel
    private let queue: EPPCInboundQueue
    private var frameReader = EPPCFrameReader()
    private var sessionKey: Data?
    private var sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    private var recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)

    init(channel: any Channel, queue: EPPCInboundQueue) {
        self.channel = channel
        self.queue = queue
    }

    func activateChainedHMAC(sessionKey: Data) {
        self.sessionKey = sessionKey
        self.sendChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
        self.recvChainMAC = Data(repeating: 0, count: PPCConstants.eppcTrailerLength)
    }

    func writeRaw(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    func readExact(_ count: Int) async throws -> Data {
        while true {
            if let bytes = frameReader.takeExact(count) { return bytes }
            guard let chunk = try await queue.next() else {
                throw PPCError.sessionClosed
            }
            try frameReader.append(chunk)
        }
    }

    func sendCOBSFrame(_ payload: Data) async throws {
        var wireBody = payload
        if let key = sessionKey {
            let mac = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: payload, previousDigest: sendChainMAC)
            sendChainMAC = mac
            wireBody.append(mac)
        } else {
            wireBody.append(contentsOf: repeatElement(UInt8(0), count: PPCConstants.eppcTrailerLength))
        }
        try await writeRaw(COBSZPE.encodeFrame(wireBody))
    }

    func receiveCOBSFrame() async throws -> Data {
        let rawEncoded = try await readUntilZeroDelimiter()
        let decoded = try COBSZPE.decode(rawEncoded)
        guard decoded.count >= PPCConstants.eppcTrailerLength else {
            throw sessionKey != nil
                ? PPCError.integrityCheckFailed
                : PPCError.truncated(
                    expected: PPCConstants.eppcTrailerLength,
                    available: decoded.count,
                    context: "EPPC mandatory 20-byte COBS frame trailer"
                )
        }
        let bodyCount = decoded.count - PPCConstants.eppcTrailerLength
        let body = Data(decoded.prefix(bodyCount))
        let trailer = Data(decoded.suffix(PPCConstants.eppcTrailerLength))

        if let key = sessionKey {
            let expected = PPCCrypto.eppcV0ChainedMAC(sessionKey: key, message: body, previousDigest: recvChainMAC)
            guard constantTimeEqual(trailer, expected) else {
                throw PPCError.integrityCheckFailed
            }
            recvChainMAC = trailer
        }
        return body
    }

    func close() async {
        try? await channel.close().get()
    }

    private func readUntilZeroDelimiter() async throws -> Data {
        while true {
            if let frame = frameReader.takeFrame() { return frame }
            guard let chunk = try await queue.next() else {
                throw PPCError.sessionClosed
            }
            try frameReader.append(chunk)
        }
    }
}
#endif

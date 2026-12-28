// WASIVNetServices.swift
// AfterTalkGUI
//
// Browser/WASI protocol service implementations running over `WASIVNetBridge`
// (`VirtualTCPIPRouter` at `10.0.2.1/24` on `L2EthernetSwitch`):
// - `WASIVNetDSIFrameTransport` & `WASIVNetDSIServer`: AFP over TCP/IP (DSI :548)
// - `WASIMacIPGateway`: MacIP/KIP Gateway (DDP type 22 <-> 10.0.2.x raw IPv4)
// - `WASIRetroHTTPProxy`: Retro HTTP Proxy (`10.0.2.1:8080` + browser `fetch()` + Retro HTML simplification)
// - `WASISLPResponder`: SLPv1/SLPv2 Service Agent on virtual UDP :427

#if os(WASI)

import Foundation
import AFPProtocol
import AFPServer
import AppleTalkCore
import MacIPGateway
import RetroProxy
import Utilities

// MARK: - 1. Outbound AFP over TCP/IP (DSI Frame Transport)

/// `DSIFrameTransport` backed by `WASIVNetTCPConnection` so `DSISession` can
/// connect to AFP over TCP/IP servers on the virtual LAN (`10.0.2.x:548` or `10.0.2.1:548`)
/// per Apple Filing Protocol 2.2 / 3.x Data Stream Interface (DSI).
actor WASIVNetDSIFrameTransport: DSIFrameTransport {
    private let host: String
    private let port: UInt16
    private var connection: WASIVNetTCPConnection?
    private var framer = DSIFramer()
    private var bufferedFrames: [Data] = []

    init(host: String, port: UInt16 = 548) {
        self.host = host
        self.port = port
    }

    func connect() async throws {
        if connection != nil { return }
        try WASINetworkAddressGuard.validate(host)
        connection = try await WASIVNetTCPConnection.connect(host: host, port: port)
        framer.reset()
        bufferedFrames.removeAll()
    }

    func send(_ frame: Data) async throws {
        guard let connection else { throw DSIError.notConnected }
        try connection.write(frame)
    }

    func recv() async throws -> Data {
        if !bufferedFrames.isEmpty {
            return bufferedFrames.removeFirst()
        }
        guard let connection else { throw DSIError.notConnected }
        while true {
            guard let chunk = await connection.read() else {
                throw DSIError.connectionClosed
            }
            let packets = try framer.feed(chunk)
            if !packets.isEmpty {
                for pkt in packets {
                    var full = DSIPacketBuilder.header(
                        flags: pkt.header.flags,
                        command: pkt.header.command,
                        requestID: pkt.header.requestID,
                        errorOrOffset: pkt.header.errorCode,
                        payloadLength: pkt.header.totalLength
                    )
                    full.append(pkt.payload)
                    bufferedFrames.append(full)
                }
                return bufferedFrames.removeFirst()
            }
        }
    }

    func disconnect() async {
        connection?.close()
        connection = nil
        framer.reset()
        bufferedFrames.removeAll()
    }
}

// MARK: - 2. Inbound AFP over TCP/IP (Virtual DSI :548 Server)

/// One inbound AFP-over-TCP/DSI client session running over `WASIVNetTCPConnection`
/// and conforming to `AFPServerSession` for `AFPServerCore` (AFP 2.2 / 3.x DSI).
actor WASIVNetDSISession: AFPServerSession {
    nonisolated let sessionID: UInt8
    nonisolated let clientDescription: String
    nonisolated var supportsAFP3: Bool { true }
    nonisolated var maxReplyQuantum: Int { 65_536 }

    private let connection: WASIVNetTCPConnection
    private var framer: DSIFramer
    private var pendingCommandQueue: [AFPIncomingCommand] = []
    private var pendingRequestIDs: [UInt16] = []
    private var pendingCommandKinds: [DSICommand] = []
    private var currentRequestID: UInt16?
    private var currentCommandKind: DSICommand = .command
    private var commandWaiter: CheckedContinuation<AFPIncomingCommand, any Error>?
    private var isClosed = false
    private var drainReplyCode: Int32?
    private var endReason: AFPServerSessionEndReason = .clientClosed
    private var readerTask: Task<Void, Never>?

    init(
        sessionID: UInt8,
        connection: WASIVNetTCPConnection,
        initialFramer: DSIFramer,
        initialPackets: [DSIFramer.Packet]
    ) {
        self.sessionID = sessionID
        self.clientDescription = "\(connection.remoteHost):\(connection.remotePort)"
        self.connection = connection
        self.framer = initialFramer
        for pkt in initialPackets {
            if pkt.header.command == .command || pkt.header.command == .write {
                if let cmd = Self.makeIncomingCommand(from: pkt) {
                    self.pendingCommandQueue.append(cmd)
                    self.pendingRequestIDs.append(pkt.header.requestID)
                    self.pendingCommandKinds.append(pkt.header.command)
                }
            }
        }
    }

    func startReading() {
        readerTask = Task { [weak self] in
            await self?.readLoop()
        }
    }

    private func readLoop() async {
        while !isClosed {
            guard let chunk = await connection.read() else {
                finish(reason: .clientClosed)
                return
            }
            let packets: [DSIFramer.Packet]
            do {
                packets = try framer.feed(chunk)
            } catch {
                finish(reason: .clientClosed)
                return
            }
            for pkt in packets {
                await handlePacket(pkt)
            }
        }
    }

    private func handlePacket(_ pkt: DSIFramer.Packet) async {
        switch pkt.header.command {
        case .tickle:
            let reply = DSIPacketBuilder.replyHeader(
                command: .tickle,
                requestID: pkt.header.requestID,
                errorCode: 0,
                payloadLength: 0
            )
            try? connection.write(reply)

        case .closeSession:
            let reply = DSIPacketBuilder.closeSessionReplyPacket(requestID: pkt.header.requestID)
            try? connection.write(reply)
            finish(reason: .clientClosed)

        case .command, .write:
            if let drainCode = drainReplyCode {
                let reply = DSIPacketBuilder.replyHeader(
                    command: pkt.header.command,
                    requestID: pkt.header.requestID,
                    errorCode: UInt32(bitPattern: drainCode),
                    payloadLength: 0
                )
                try? connection.write(reply)
                return
            }
            guard let incoming = Self.makeIncomingCommand(from: pkt) else { return }
            if let waiter = commandWaiter {
                commandWaiter = nil
                currentRequestID = pkt.header.requestID
                currentCommandKind = pkt.header.command
                waiter.resume(returning: incoming)
            } else {
                pendingCommandQueue.append(incoming)
                pendingRequestIDs.append(pkt.header.requestID)
                pendingCommandKinds.append(pkt.header.command)
            }

        case .attention, .openSession, .getStatus:
            break
        }
    }

    private static func makeIncomingCommand(from pkt: DSIFramer.Packet) -> AFPIncomingCommand? {
        if pkt.header.command == .write {
            let offset = Int(pkt.header.errorCode)
            guard offset > 0 && offset <= pkt.payload.count else { return nil }
            let cmdBytes = pkt.payload.prefix(offset)
            let writeBytes = pkt.payload.dropFirst(offset)
            guard let code = cmdBytes.first else { return nil }
            return AFPIncomingCommand(commandCode: code, payload: Data(cmdBytes), writeData: Data(writeBytes))
        }
        guard let code = pkt.payload.first else { return nil }
        return AFPIncomingCommand(commandCode: code, payload: pkt.payload, writeData: nil)
    }

    func receiveCommand() async throws -> AFPIncomingCommand {
        if !pendingCommandQueue.isEmpty {
            let cmd = pendingCommandQueue.removeFirst()
            currentRequestID = pendingRequestIDs.removeFirst()
            currentCommandKind = pendingCommandKinds.removeFirst()
            return cmd
        }
        if isClosed || drainReplyCode != nil {
            throw DSIError.connectionClosed
        }
        return try await withCheckedThrowingContinuation { cont in
            if !pendingCommandQueue.isEmpty {
                let cmd = pendingCommandQueue.removeFirst()
                currentRequestID = pendingRequestIDs.removeFirst()
                currentCommandKind = pendingCommandKinds.removeFirst()
                cont.resume(returning: cmd)
            } else if isClosed || drainReplyCode != nil {
                cont.resume(throwing: DSIError.connectionClosed)
            } else {
                commandWaiter = cont
            }
        }
    }

    func sendResponse(_ response: AFPServerResponse) async throws {
        guard let reqID = currentRequestID else { return }
        currentRequestID = nil
        var frame = DSIPacketBuilder.replyHeader(
            command: currentCommandKind,
            requestID: reqID,
            errorCode: UInt32(bitPattern: response.errorCode),
            payloadLength: UInt32(response.payload.count)
        )
        frame.append(response.payload)
        try connection.write(frame)
    }

    func requestWriteData(bufferSize: Int) async throws -> Data {
        _ = bufferSize
        return Data()
    }

    func sendAttention(_ flags: UInt16) async throws {
        var payload = Data(capacity: 2)
        payload.append(UInt8((flags >> 8) & 0xFF))
        payload.append(UInt8(flags & 0xFF))
        let frame = DSIPacketBuilder.commandPacket(requestID: 0, command: .attention, payload: payload)
        try connection.write(frame)
    }

    func beginDrain(reply: Int32) async {
        drainReplyCode = reply
        while !pendingRequestIDs.isEmpty {
            let reqID = pendingRequestIDs.removeFirst()
            let kind = pendingCommandKinds.removeFirst()
            _ = pendingCommandQueue.removeFirst()
            let frame = DSIPacketBuilder.replyHeader(
                command: kind,
                requestID: reqID,
                errorCode: UInt32(bitPattern: reply),
                payloadLength: 0
            )
            try? connection.write(frame)
        }
        if let waiter = commandWaiter {
            commandWaiter = nil
            waiter.resume(throwing: DSIError.connectionClosed)
        }
    }

    func close() async {
        finish(reason: .serverStopped)
    }

    func closeReason() async -> AFPServerSessionEndReason {
        endReason
    }

    private func finish(reason: AFPServerSessionEndReason) {
        guard !isClosed else { return }
        isClosed = true
        endReason = reason
        readerTask?.cancel()
        readerTask = nil
        connection.close()
        if let waiter = commandWaiter {
            commandWaiter = nil
            waiter.resume(throwing: DSIError.connectionClosed)
        }
    }
}

/// Virtual TCP/DSI server listening on `10.0.2.1:<port>` (default `548`) and handing
/// opened DSI sessions directly to AfterTalk's live `AFPServerCore`.
actor WASIVNetDSIServer {
    let port: UInt16
    private let core: AFPServerCore
    private var listener: WASIVNetTCPListener?
    private var acceptTask: Task<Void, Never>?
    private var nextSessionID: UInt8 = 1
    private(set) var isRunning = false

    init(core: AFPServerCore, port: UInt16 = 548) {
        self.core = core
        self.port = port
    }

    func start() throws {
        guard !isRunning else { return }
        let listener = try WASIVNetTCPListener.listen(port: port)
        self.listener = listener
        self.isRunning = true
        acceptTask = Task { [weak self] in
            for await conn in listener.incoming {
                await self?.handleConnection(conn)
            }
        }
    }

    func stop() {
        isRunning = false
        acceptTask?.cancel()
        acceptTask = nil
        listener?.close()
        listener = nil
    }

    private func handleConnection(_ conn: WASIVNetTCPConnection) {
        Task { [weak self] in
            guard let self else { conn.close(); return }
            var framer = DSIFramer()
            while let chunk = await conn.read() {
                let packets: [DSIFramer.Packet]
                do {
                    packets = try framer.feed(chunk)
                } catch {
                    conn.close()
                    return
                }
                for (idx, pkt) in packets.enumerated() {
                    switch pkt.header.command {
                    case .getStatus:
                        let info = await self.core.dsiServerInfo(tcpPort: self.port)
                        var reply = DSIPacketBuilder.replyHeader(
                            command: .getStatus,
                            requestID: pkt.header.requestID,
                            errorCode: 0,
                            payloadLength: UInt32(info.count)
                        )
                        reply.append(info)
                        try? conn.write(reply)

                    case .openSession:
                        // Advertise Server Request Quantum (option 0x00, 4 bytes BE = 65536)
                        var opts = Data()
                        opts.append(0x00)
                        opts.append(0x04)
                        opts.append(contentsOf: UInt32(65_536).bigEndianBytes)
                        var reply = DSIPacketBuilder.replyHeader(
                            command: .openSession,
                            requestID: pkt.header.requestID,
                            errorCode: 0,
                            payloadLength: UInt32(opts.count)
                        )
                        reply.append(opts)
                        try? conn.write(reply)

                        let sid = await self.allocateSessionID()
                        let trailing = Array(packets.dropFirst(idx + 1))
                        let session = WASIVNetDSISession(
                            sessionID: sid,
                            connection: conn,
                            initialFramer: framer,
                            initialPackets: trailing
                        )
                        await session.startReading()
                        await self.core.acceptExternalSession(session)
                        return

                    case .closeSession:
                        let reply = DSIPacketBuilder.closeSessionReplyPacket(requestID: pkt.header.requestID)
                        try? conn.write(reply)
                        conn.close()
                        return

                    default:
                        break
                    }
                }
            }
            conn.close()
        }
    }

    private func allocateSessionID() -> UInt8 {
        let id = nextSessionID
        nextSessionID = nextSessionID == 255 ? 1 : nextSessionID + 1
        return id
    }
}

// MARK: - 3. Virtual SLPv1 / SLPv2 Responder (UDP :427)

/// Pure-Swift SLPv1 (RFC 2165 `224.0.1.22:427`) and SLPv2 (RFC 2608 `239.255.255.253:427`)
/// Service Agent running on `WASIVNetUDPSocket` so Classic Mac OS 8.5–9 Network Browser
/// and `SLPAFPBrowser` discover AfterTalk's virtual TCP/DSI AFP server (`10.0.2.1:548`).
actor WASISLPResponder {
    private var socket: WASIVNetUDPSocket?
    private var readTask: Task<Void, Never>?
    private var registrations: [SLPServiceRegistration] = []
    private let localAddresses: Set<String>

    init(serverName: String, host: String = "10.0.2.1", afpPort: UInt16 = 548) {
        self.localAddresses = [host]
        self.registrations = [
            SLPServiceRegistration.afpOverTCP(name: serverName, host: host, port: afpPort)
        ]
    }

    func start() throws {
        guard socket == nil else { return }
        let sock = try WASIVNetUDPSocket.open(
            port: SLPConstants.port,
            multicastGroups: [SLPConstants.v1MulticastAddress, SLPConstants.v2MulticastAddress]
        )
        self.socket = sock
        readTask = Task { [weak self] in
            for await dg in sock.incoming {
                await self?.handleDatagram(dg)
            }
        }
    }

    func stop() {
        readTask?.cancel()
        readTask = nil
        socket?.close()
        socket = nil
    }

    private func handleDatagram(_ dg: WASIVNetUDPDatagram) {
        guard let packet = try? SLPCodec.decode(dg.data) else { return }
        guard let reply = SLPServiceResponder.handleRequest(
            packet,
            registrations: registrations,
            localAddresses: localAddresses,
            receivedViaMulticast: true
        ) else { return }
        if let encoded = try? SLPCodec.encodeForUDP(reply) {
            socket?.send(to: dg.sourceHost, port: dg.sourcePort, data: encoded)
        }
    }
}

// MARK: - 4. Virtual MacIP / KIP Gateway (DDP Type 22 <-> VirtualTCPIPRouter)

/// Browser/WASI MacIP / KIP Gateway bridging Classic Mac AppleTalk DDP type 22
/// (`MacIPConstants.ddpProtocolIP` on static socket 72) into `VirtualTCPIPRouter`
/// (`10.0.2.1/24`) using the verified wire codecs in `MacIPGateway` (`KIPATPHeader`,
/// `KIPControlMessage`, `MacIPLeaseManager`, `IPv4Packet`, `IPv4Reassembler`).
///
/// Verified against:
/// - IETF `draft-ietf-appleip-MacIP-02` & Netatalk `macipgw`
/// - Apple `MacTCP 2.0.6` (`iplp 128`) & `Apple IP Gateway 1.0` (`DRVR 69`)
actor WASIMacIPGateway {
    let configuration: MacIPGatewayConfiguration
    private let node: AppleTalkNode
    private var leases: MacIPLeaseManager
    private var reassembler = IPv4Reassembler()
    private var socket: AppleTalkSocket?
    private var ddpReadTask: Task<Void, Never>?
    private var registeredIPs: Set<String> = []
    private var isRunning = false
    private var startedAt: Date?

    private var totalPacketsRx: UInt64 = 0
    private var totalPacketsTx: UInt64 = 0
    private var totalBytesRx: UInt64 = 0
    private var totalBytesTx: UInt64 = 0
    private var onSnapshot: (@Sendable (MacIPGatewaySnapshot) -> Void)?

    init(
        node: AppleTalkNode,
        configuration: MacIPGatewayConfiguration,
        onSnapshot: (@Sendable (MacIPGatewaySnapshot) -> Void)? = nil
    ) {
        self.node = node
        self.configuration = configuration
        self.onSnapshot = onSnapshot
        self.leases = MacIPLeaseManager(
            subnet: configuration.subnet,
            gatewayIP: configuration.gatewayIP,
            poolRange: configuration.poolRange,
            leaseDuration: configuration.leaseDuration
        )
    }

    func start() async throws -> AppleTalkAddress {
        guard !isRunning else {
            return socket?.boundAddress ?? AppleTalkAddress(network: 65280, node: 1, socket: configuration.socket)
        }
        _ = try await node.start()
        let sock: AppleTalkSocket
        do {
            sock = try await node.openSocket(configuration.socket, capacity: 256)
        } catch AppleTalkNodeError.socketInUse {
            sock = try await node.openSocket(nil, capacity: 256)
        }
        self.socket = sock
        self.isRunning = true
        self.startedAt = Date()

        // Advertise `<gatewayIP>:IPGATEWAY@*` per Apple IP Gateway 1.0 (`DRVR 69`) & MacTCP 2.0.6.
        try? sock.registerNBPName(
            object: configuration.gatewayIP.description,
            type: MacIPConstants.nbpGatewayType,
            zone: configuration.zone
        )
        // Also advertise gateway IP as `IPADDRESS` for NBP ARP lookups to `10.0.2.1`.
        try? sock.registerNBPName(
            object: configuration.gatewayIP.description,
            type: MacIPConstants.nbpAddressType,
            zone: configuration.zone
        )

        WASIVNetRegistry.shared.setMacIPReceiveHandler { [weak self] rawIPv4 in
            Task { await self?.handleRouterToMacIPPacket(rawIPv4) }
        }

        ddpReadTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard let dg = try? await sock.readDDP() else { break }
                await self.handleIncomingDDP(dg)
            }
        }

        emitSnapshot()
        return sock.boundAddress
    }

    func stop() async {
        isRunning = false
        ddpReadTask?.cancel()
        ddpReadTask = nil
        WASIVNetRegistry.shared.setMacIPReceiveHandler(nil)
        for ip in registeredIPs {
            WASIVNetRegistry.shared.unregisterMacIPHost(ip)
        }
        registeredIPs.removeAll()
        socket?.closeNow()
        socket = nil
        emitSnapshot()
    }

    func currentSnapshot() -> MacIPGatewaySnapshot {
        MacIPGatewaySnapshot(
            isRunning: isRunning,
            gatewayName: configuration.gatewayName,
            interface: "wasm0",
            boundAddress: socket?.boundAddress,
            subnet: configuration.subnet,
            gatewayIP: configuration.gatewayIP,
            dnsServer: configuration.dnsServer,
            leases: leases.activeLeases(),
            activeTCPConnections: 0,
            activeUDPFlows: 0,
            totalPacketsRx: totalPacketsRx,
            totalPacketsTx: totalPacketsTx,
            totalBytesRx: totalBytesRx,
            totalBytesTx: totalBytesTx,
            startedAt: startedAt
        )
    }

    private func emitSnapshot() {
        onSnapshot?(currentSnapshot())
    }

    private func ensureRegisteredWithRouter(_ ip: IPv4Address) {
        let key = ip.description
        if !registeredIPs.contains(key) {
            registeredIPs.insert(key)
            WASIVNetRegistry.shared.registerMacIPHost(key)
        }
    }

    private func handleIncomingDDP(_ dg: AppleTalkDatagram) async {
        if dg.protocolType == DDPConstants.protocolATP {
            await handleKIPATP(dg)
        } else if dg.protocolType == MacIPConstants.ddpProtocolIP {
            await handleMacIPData(dg)
        }
    }

    private func handleKIPATP(_ dg: AppleTalkDatagram) async {
        guard let atp = KIPATPHeader.parse(dg.payload), atp.isRequest else { return }
        guard let req = KIPControlMessage.parse(atp.data), let op = req.knownOpcode else { return }
        let srcAddr = AppleTalkAddress(network: dg.sourceNet, node: dg.sourceNode, socket: dg.sourceSocket)

        let replyMsg: KIPControlMessage
        switch op {
        case .ipAssign:
            if let lease = leases.assignDynamic(for: srcAddr, linkSource: dg.linkSource) {
                ensureRegisteredWithRouter(lease.ipAddress)
                replyMsg = KIPControlMessage(
                    opcode: KIPOpcode.ipAssign.rawValue,
                    ipAddress: lease.ipAddress,
                    nameServer: configuration.dnsServer,
                    broadcast: configuration.subnet.broadcast,
                    gatewayIP: configuration.gatewayIP,
                    subnetMask: configuration.subnet.mask,
                    secondaryNameServer: configuration.secondaryDNSServer ?? .zero,
                    leaseDurationSeconds: UInt32(configuration.leaseDuration)
                )
            } else {
                replyMsg = KIPControlMessage(opcode: KIPOpcode.ipError.rawValue, text: "No free MacIP addresses")
            }

        case .ipServer:
            replyMsg = KIPControlMessage(
                opcode: KIPOpcode.ipServer.rawValue,
                ipAddress: configuration.gatewayIP,
                nameServer: configuration.dnsServer,
                broadcast: configuration.subnet.broadcast,
                gatewayIP: configuration.gatewayIP,
                subnetMask: configuration.subnet.mask,
                secondaryNameServer: configuration.secondaryDNSServer ?? .zero
            )

        case .ipStatic:
            switch leases.registerStatic(ip: req.ipAddress, for: srcAddr, linkSource: dg.linkSource) {
            case .success(let lease):
                ensureRegisteredWithRouter(lease.ipAddress)
                replyMsg = KIPControlMessage(
                    opcode: KIPOpcode.ipStatic.rawValue,
                    ipAddress: lease.ipAddress,
                    nameServer: configuration.dnsServer,
                    broadcast: configuration.subnet.broadcast,
                    gatewayIP: configuration.gatewayIP,
                    subnetMask: configuration.subnet.mask
                )
            case .failure(let err):
                replyMsg = KIPControlMessage(opcode: KIPOpcode.ipError.rawValue, text: "\(err)")
            }

        case .ipRelease:
            if let released = leases.release(ip: req.ipAddress.isZero ? nil : req.ipAddress, for: srcAddr) {
                let key = released.ipAddress.description
                registeredIPs.remove(key)
                WASIVNetRegistry.shared.unregisterMacIPHost(key)
            }
            replyMsg = KIPControlMessage(opcode: KIPOpcode.ipRelease.rawValue, ipAddress: req.ipAddress)

        case .ipBroadcast:
            replyMsg = KIPControlMessage(
                opcode: KIPOpcode.ipBroadcast.rawValue,
                ipAddress: configuration.subnet.broadcast,
                broadcast: configuration.subnet.broadcast,
                gatewayIP: configuration.gatewayIP,
                subnetMask: configuration.subnet.mask
            )

        case .ipName:
            let host = req.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let resolved: IPv4Address = (host == "aftertalk.internal" || host == "gateway.internal" || host == "aftertalk")
                ? configuration.gatewayIP
                : .zero
            replyMsg = KIPControlMessage(
                opcode: resolved.isZero ? KIPOpcode.ipError.rawValue : KIPOpcode.ipName.rawValue,
                ipAddress: resolved,
                nameServer: configuration.dnsServer,
                gatewayIP: configuration.gatewayIP
            )

        case .ipError:
            return
        }

        // Authentic MacIP ATP reply header (`TResp | EOM = 0x90`, user bytes = version 1 `0x00010000`)
        let atpReply = KIPATPHeader.buildResponse(
            transactionID: atp.transactionID,
            sequenceNumber: 0,
            eom: true,
            userBytes: (0x00, UInt8(MacIPConstants.protocolVersion), 0x00, 0x00),
            data: replyMsg.encode()
        )

        if let sock = socket {
            try? await sock.sendDDP(
                destination: srcAddr,
                sourceSocket: sock.number,
                protocolType: DDPConstants.protocolATP,
                payload: atpReply
            )
        }
        emitSnapshot()
    }

    private func handleMacIPData(_ dg: AppleTalkDatagram) async {
        guard let parsed = IPv4Packet.parse(dg.payload) else { return }
        let srcAddr = AppleTalkAddress(network: dg.sourceNet, node: dg.sourceNode, socket: dg.sourceSocket)
        totalPacketsRx &+= 1
        totalBytesRx &+= UInt64(dg.payload.count)

        leases.gleanPacket(
            sourceIP: parsed.source,
            from: srcAddr,
            linkSource: dg.linkSource,
            byteCount: dg.payload.count
        )
        ensureRegisteredWithRouter(parsed.source)

        let completePacket: IPv4Packet
        if parsed.isFragmented {
            guard let assembled = reassembler.process(parsed) else { return }
            completePacket = assembled
        } else {
            completePacket = parsed
        }

        // Clamp TCP MSS <= 536 so return segments fit inside 576-byte DDP payloads cleanly.
        let clamped = clampTCPMSSIfNeeded(completePacket, maxMSS: MacIPMTU.clampedTCPMSS)
        let raw = clamped.serialize()

        // Mac-to-Mac direct forwarding within MacIP lease table
        if let peerTarget = leases.resolve(ip: clamped.destination),
           clamped.destination != configuration.gatewayIP,
           clamped.destination != clamped.source {
            await sendRawIPv4ToMac(raw, destinationIP: clamped.destination, target: peerTarget.address)
            return
        }

        // Inject raw IPv4 directly into VirtualTCPIPRouter (handles 10.0.2.1 services + L2 guests)
        WASIVNetRegistry.shared.sendMacIPPacket(raw)
        emitSnapshot()
    }

    private func handleRouterToMacIPPacket(_ rawIPv4: Data) async {
        guard isRunning, let parsed = IPv4Packet.parse(rawIPv4) else { return }
        guard let target = leases.resolve(ip: parsed.destination) else { return }
        await sendRawIPv4ToMac(rawIPv4, destinationIP: parsed.destination, target: target.address)
    }

    private func sendRawIPv4ToMac(_ rawIPv4: Data, destinationIP: IPv4Address, target: AppleTalkAddress) async {
        guard let sock = socket, let parsed = IPv4Packet.parse(rawIPv4) else { return }
        let fragments = parsed.fragment(mtu: configuration.mtu)
        for frag in fragments {
            try? await sock.sendDDP(
                destination: target,
                sourceSocket: sock.number,
                protocolType: MacIPConstants.ddpProtocolIP,
                payload: frag
            )
            totalPacketsTx &+= 1
            totalBytesTx &+= UInt64(frag.count)
            leases.recordOutbound(to: destinationIP, byteCount: frag.count)
        }
        emitSnapshot()
    }
}

// MARK: - 5. Virtual Retro HTTP Proxy (`10.0.2.1:8080`)

/// Pure-Swift RFC 9112 HTTP/1.0 & HTTP/1.1 Retro HTTP Proxy listening on
/// `VirtualTCPIPRouter` (`10.0.2.1:<port>`).
///
/// - Serves built-in Classic Mac HTML 3.2/4.01 demo pages for `http://aftertalk.internal/`,
///   `http://10.0.2.1/`, and `http://gateway.internal/`
/// - Proxies external HTTP URLs through browser `fetch()` (`WASIVNetHTTPFetcher`)
/// - Simplifies HTML5 documents using a deterministic state-machine HTML tokenizer
///   (stripping `<script>`, `<style>`, `<svg>`, rewriting `https://` -> `http://`)
///   when configured in `.retro` or `.passthrough` mode.
actor WASIRetroHTTPProxy {
    struct Stats: Sendable {
        let activeConnections: Int
        let totalRequests: UInt64
        let totalBytes: UInt64
    }

    private var config: RetroHTTPProxyConfiguration
    private let logBuffer: RetroProxyLogBuffer
    private let onUpdate: @Sendable (Stats) -> Void

    private var listener: WASIVNetTCPListener?
    private var acceptTask: Task<Void, Never>?
    private var activeConnections = 0
    private var totalRequests: UInt64 = 0
    private var totalBytes: UInt64 = 0

    init(
        configuration: RetroHTTPProxyConfiguration,
        logBuffer: RetroProxyLogBuffer,
        onUpdate: @escaping @Sendable (Stats) -> Void
    ) {
        self.config = configuration
        self.logBuffer = logBuffer
        self.onUpdate = onUpdate
    }

    func updateConfiguration(_ newConfig: RetroHTTPProxyConfiguration) {
        self.config = newConfig
    }

    func start() throws -> UInt16 {
        let port = config.port
        let listener = try WASIVNetTCPListener.listen(port: port)
        self.listener = listener
        acceptTask = Task { [weak self] in
            for await conn in listener.incoming {
                await self?.spawnConnection(conn)
            }
        }
        return port
    }

    func stop() {
        acceptTask?.cancel()
        acceptTask = nil
        listener?.close()
        listener = nil
    }

    private func spawnConnection(_ conn: WASIVNetTCPConnection) {
        activeConnections += 1
        emitStats()
        Task { [weak self] in
            await self?.handleConnection(conn)
        }
    }

    private func handleConnection(_ conn: WASIVNetTCPConnection) async {
        defer {
            conn.close()
            activeConnections = max(0, activeConnections - 1)
            emitStats()
        }

        // Accumulate HTTP request head until CRLFCRLF (RFC 9112 §2.1)
        var rawRequest = Data()
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while rawRequest.count < 65_536 {
            guard let chunk = await conn.read() else { break }
            rawRequest.append(chunk)
            if rawRequest.range(of: delimiter) != nil { break }
        }
        guard !rawRequest.isEmpty, let parsed = Self.parseHTTPRequestHead(rawRequest) else {
            return
        }

        let targetURL = Self.resolveTargetURL(target: parsed.target, hostHeader: parsed.hostHeader)
        let clientAddr = conn.remoteHost.isEmpty ? "10.0.2.x" : conn.remoteHost

        let (statusCode, reason, contentType, body): (Int, String, String, Data)
        if Self.isBuiltInLocalURL(targetURL) {
            let html = Self.renderBuiltInPage(url: targetURL, mode: config.transformMode, port: config.port)
            (statusCode, reason, contentType, body) = (200, "OK", "text/html; charset=iso-8859-1", Data(html.utf8))
        } else {
            // Try direct virtual TCP / Wisp HTTP/1.0 first for plain HTTP targets (returns nil
            // synchronously in <1ms with zero network requests when Wisp uplink is disabled,
            // and routes cleanly over Wisp without browser CORS failures when Wisp is enabled).
            let fetched: WASIVNetHTTPResponse
            if let wispFetched = await Self.fetchViaVirtualTCP(method: parsed.method, urlString: targetURL) {
                fetched = wispFetched
            } else {
                fetched = await WASIVNetHTTPFetcher.fetch(method: parsed.method, url: Self.prepareUpstreamURL(targetURL, config: config))
            }
            if let err = fetched.error, fetched.body.isEmpty {
                let fallbackHTML = Self.renderFallbackPage(requestedURL: targetURL, error: err)
                (statusCode, reason, contentType, body) = (502, "Bad Gateway", "text/html; charset=iso-8859-1", Data(fallbackHTML.utf8))
            } else {
                let processedBody: Data
                let ctLower = fetched.contentType.lowercased()
                if ctLower.contains("text/html") || ctLower.contains("application/xhtml") {
                    let rawHTML = String(decoding: fetched.body, as: UTF8.self)
                    let simplified = Self.transformHTML(rawHTML, mode: config.transformMode)
                    processedBody = Data(simplified.utf8)
                } else {
                    processedBody = fetched.body
                }
                let code = fetched.status > 0 ? fetched.status : 200
                (statusCode, reason, contentType, body) = (code, Self.reasonPhrase(for: code), fetched.contentType, processedBody)
            }
        }

        let responseHeader =
            "HTTP/1.0 \(statusCode) \(reason)\r\n"
            + "Server: AfterTalk-RetroProxy/1.0 (WASI)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Connection: close\r\n"
            + "\r\n"

        var wireResponse = Data(responseHeader.utf8)
        if parsed.method != "HEAD" {
            wireResponse.append(body)
        }
        try? conn.write(wireResponse)

        totalRequests &+= 1
        totalBytes &+= UInt64(wireResponse.count)

        _ = logBuffer.append(
            kind: .httpProxy,
            clientAddress: clientAddr,
            summary: "\(parsed.method) \(targetURL)",
            status: "\(statusCode) \(reason)",
            bytesTransferred: UInt64(wireResponse.count),
            isError: statusCode >= 400
        )
        emitStats()
    }

    private func emitStats() {
        onUpdate(Stats(
            activeConnections: activeConnections,
            totalRequests: totalRequests,
            totalBytes: totalBytes
        ))
    }

    // MARK: - RFC 9112 Request Line & Header Parser (No Regex)

    private struct ParsedHTTPRequest {
        let method: String
        let target: String
        let hostHeader: String
    }

    private static func parseHTTPRequestHead(_ data: Data) -> ParsedHTTPRequest? {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let first = lines.first, !first.isEmpty else { return nil }
        let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var host = ""
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "host" {
                    host = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        return ParsedHTTPRequest(method: method, target: target, hostHeader: host)
    }

    private static func resolveTargetURL(target: String, hostHeader: String) -> String {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return target
        }
        let host = hostHeader.isEmpty ? "aftertalk.internal" : hostHeader
        let path = target.hasPrefix("/") ? target : "/\(target)"
        return "http://\(host)\(path)"
    }

    private static func isBuiltInLocalURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else {
            return true
        }
        return host == "aftertalk.internal"
            || host == "gateway.internal"
            || host == "proxy.internal"
            || host == "aftertalk.local"
            || host == "10.0.2.1"
            || host == "127.0.0.1"
            || host == "localhost"
    }

    /// Performs a raw HTTP/1.0 request over `WASIVNetTCPConnection` (routed through Wisp
    /// v1/v2 uplink when configured via `?wisp=wss://...` or `afterTalkDemo.wisp.enable`).
    private static func fetchViaVirtualTCP(method: String, urlString: String) async -> WASIVNetHTTPResponse? {
        guard let url = URL(string: urlString),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        let port = UInt16(url.port ?? 80)
        guard let upstream = try? await WASIVNetTCPConnection.connect(host: host, port: port, timeout: .seconds(4)) else {
            return nil
        }
        defer { upstream.close() }

        let path = url.path.isEmpty ? "/" : url.path
        let target = url.query.map { "\(path)?\($0)" } ?? path
        let req = "\(method) \(target) HTTP/1.0\r\nHost: \(host)\r\nUser-Agent: AfterTalk-RetroProxy/1.0\r\nConnection: close\r\n\r\n"
        guard (try? upstream.write(Data(req.utf8))) != nil else { return nil }

        var raw = Data()
        while raw.count < 2 * 1024 * 1024 {
            guard let chunk = await upstream.read() else { break }
            raw.append(chunk)
        }
        guard !raw.isEmpty else { return nil }

        let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = raw.range(of: sep) else {
            return WASIVNetHTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: raw, error: nil)
        }
        let headerText = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
        let body = Data(raw[range.upperBound...])
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        var status = 200
        if let first = lines.first {
            let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            if parts.count >= 2, let code = Int(parts[1]) {
                status = code
            }
        }
        var contentType = "text/html; charset=utf-8"
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "content-type" {
                    contentType = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        return WASIVNetHTTPResponse(status: status, contentType: contentType, body: body, error: nil)
    }

    private static func prepareUpstreamURL(_ urlString: String, config: RetroHTTPProxyConfiguration) -> String {
        if config.transformMode == .wayback {
            return "\(config.waybackBaseURL)/web/\(config.waybackDate)id_/\(urlString)"
        }
        if config.upgradeHTTPToHTTPS && urlString.lowercased().hasPrefix("http://") {
            // Keep known plain-HTTP vintage sites over HTTP, upgrade modern domains to HTTPS
            if !urlString.lowercased().contains("info.cern.ch") && !urlString.lowercased().contains("68k.news") {
                return "https://" + urlString.dropFirst(7)
            }
        }
        return urlString
    }

    private static func reasonPhrase(for code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 502: return "Bad Gateway"
        case 504: return "Gateway Timeout"
        default: return "OK"
        }
    }

    // MARK: - Deterministic Tokenizer-Based Retro HTML Simplifier (No Regex)

    /// State-machine HTML tokenizer that strips modern `<script>`, `<style>`, `<svg>`,
    /// `<noscript>`, and `<iframe>` blocks in `.retro` mode and downgrades `https://`
    /// URLs to `http://` for Classic Mac OS browsers (Netscape 1–4, IE 3–5, iCab).
    private static func transformHTML(_ input: String, mode: RetroTransformMode) -> String {
        let downgraded = input.replacingOccurrences(of: "https://", with: "http://")
        guard mode == .retro else { return downgraded }

        let strippedTags: Set<String> = ["script", "style", "svg", "noscript", "iframe", "template"]
        var output = ""
        output.reserveCapacity(downgraded.count)

        var idx = downgraded.startIndex
        var skipDepth = 0
        var skipTagName = ""

        while idx < downgraded.endIndex {
            let ch = downgraded[idx]
            if ch == "<", let closeIdx = downgraded[idx...].firstIndex(of: ">") {
                let rawTag = String(downgraded[downgraded.index(after: idx)..<closeIdx])
                let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                let isClosing = trimmed.hasPrefix("/")
                let nameSlice = isClosing ? trimmed.dropFirst() : trimmed[...]
                let tagName = String(nameSlice.prefix(while: { $0.isLetter || $0.isNumber || $0 == "!" || $0 == "-" })).lowercased()

                if skipDepth > 0 {
                    if isClosing && tagName == skipTagName {
                        skipDepth -= 1
                    } else if !isClosing && tagName == skipTagName && !trimmed.hasSuffix("/") {
                        skipDepth += 1
                    }
                } else if strippedTags.contains(tagName) {
                    if !isClosing && !trimmed.hasSuffix("/") {
                        skipDepth = 1
                        skipTagName = tagName
                    }
                } else {
                    output.append(contentsOf: downgraded[idx...closeIdx])
                }
                idx = downgraded.index(after: closeIdx)
            } else {
                if skipDepth == 0 {
                    output.append(ch)
                }
                idx = downgraded.index(after: idx)
            }
        }

        return "<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 4.01 Transitional//EN\">\r\n" + output
    }

    private static func renderBuiltInPage(url: String, mode: RetroTransformMode, port: UInt16) -> String {
        """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">
        <html>
        <head><title>AfterTalk Virtual LAN Gateway (10.0.2.1)</title></head>
        <body bgcolor="#DDDDDD" text="#000000" link="#0000CC" vlink="#551A8B">
        <center>
        <table width="560" border="1" cellpadding="10" cellspacing="0" bgcolor="#FFFFFF">
        <tr><td bgcolor="#CCCCEE">
        <font face="Charcoal, Geneva, Helvetica, sans-serif" size="+1"><b>AfterTalk In-Browser Virtual TCP/IP Gateway</b></font>
        </td></tr>
        <tr><td>
        <font face="Geneva, Helvetica, sans-serif" size="-1">
        <p>Welcome! Your Classic Macintosh reached <b>aftertalk.internal</b> (<code>10.0.2.1:\(port)</code>) live over AfterTalk's in-browser userspace TCP/IP stack and Retro HTTP Proxy (<b>\(mode.displayLabel)</b>).</p>
        <p><b>Requested URL:</b> <code>\(url)</code></p>
        <hr>
        <p><b>Active Virtual LAN Services on 10.0.2.1:</b></p>
        <ul>
          <li><b>DHCPv4 Server:</b> <code>10.0.2.100 &ndash; 10.0.2.199</code> (subnet <code>10.0.2.0/24</code>)</li>
          <li><b>Local DNS:</b> <code>aftertalk.internal</code> &rarr; <code>10.0.2.1</code></li>
          <li><b>AFP over TCP/IP (DSI):</b> <code>afp://10.0.2.1:548/</code></li>
          <li><b>Retro HTTP Proxy:</b> <code>http://10.0.2.1:\(port)/</code></li>
          <li><b>MacIP Gateway:</b> AppleTalk DDP type 22 &harr; <code>10.0.2.0/24</code></li>
          <li><b>SLP / Bonjour Discovery:</b> UDP <code>224.0.1.22:427</code> / <code>239.255.255.253:427</code></li>
        </ul>
        <p><b>Try Classic Web Links:</b>
          <a href="http://aftertalk.internal/status">Gateway Status</a> &middot;
          <a href="http://info.cern.ch/">info.cern.ch (First Website)</a>
        </p>
        </font>
        </td></tr>
        </table>
        </center>
        </body>
        </html>
        """
    }

    private static func renderFallbackPage(requestedURL: String, error: String) -> String {
        """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 3.2 Final//EN">
        <html>
        <head><title>AfterTalk Retro Proxy — Upstream Notice</title></head>
        <body bgcolor="#DDDDDD" text="#000000">
        <table width="540" border="1" cellpadding="10" cellspacing="0" bgcolor="#FFFFFF" align="center">
        <tr><td bgcolor="#EEEEEE"><b>AfterTalk Browser Retro HTTP Proxy</b></td></tr>
        <tr><td>
        <p>The browser sandbox could not directly fetch <code>\(requestedURL)</code> (CORS or offline restriction).</p>
        <p><b>Detail:</b> <code>\(error)</code></p>
        <p><a href="http://aftertalk.internal/">Return to AfterTalk Virtual Gateway Home</a></p>
        </td></tr>
        </table>
        </body>
        </html>
        """
    }
}

#endif

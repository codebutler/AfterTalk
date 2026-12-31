#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore

/// The server's hardware address could not be verified (no AARP answer,
/// or conflicting answers, or another station is bound to the address).
public enum AppleTalkBindingError: Error, Sendable, CustomStringConvertible {
    case unverified
    public var description: String { "the server's hardware address could not be verified" }
}

/// AFP over AppleTalk: finds the server, then runs each AFP request over an ASP session (*Inside
/// AppleTalk, 2nd Ed.*, Ch. 11 and 13).
public actor AppleTalkTransport: AFPTransport {
    /// One ASP quantum: eight ATP packets of 578 bytes. The server may take
    /// less per request, which the write flow handles, but it will never take
    /// more in one go.
    public var maximumWriteSize: Int { 8 * 578 }

    private let interface: String
    private let serverSLS: AppleTalkAddress
    private let sourceSocket: UInt8
    private let localNode: UInt8
    private let ioFactory: @Sendable () throws -> any AppleTalkDatagramIO
    private var io: (any AppleTalkDatagramIO)?
    private var dispatcher: AppleTalkPacketDispatcher?
    private var aspClient: ASPClient?
    private var isConnected = false
    private var hasSession = false
    /// Whether other sockets use the same link, so that this one can stay open without keeping them out.
    private let sharesLink: Bool
    private let timing: ASPSessionTiming
    private var lossHandler: (@Sendable (ASPSessionLoss) -> Void)?
    private var lost = false
    private var pinned: (verifier: any AppleTalkLinkVerifying, address: AppleTalkAddress)?

    private func unpin() async {
        if let pinned { await pinned.verifier.unpinBinding(pinned.address) }
        pinned = nil
    }

    public init(
        interface: String, serverSLS: AppleTalkAddress, sourceSocket: UInt8 = 244, localNode: UInt8 = 1,
        timing: ASPSessionTiming = .standard, sharesLink: Bool = false,
        ioFactory: @escaping @Sendable () throws -> any AppleTalkDatagramIO
    ) {
        self.interface = interface
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.localNode = localNode
        self.timing = timing
        self.sharesLink = sharesLink
        self.ioFactory = ioFactory
    }

    /// Run over one bound socket of an `AppleTalkNode`: the socket's number
    /// is the workstation session socket and its node address is ours, so
    /// nothing is acquired and no other socket's traffic is seen.
    public init(serverSLS: AppleTalkAddress, socket: any AppleTalkBoundSocketIO, timing: ASPSessionTiming = .standard) {
        self.init(
            interface: "node", serverSLS: serverSLS, sourceSocket: socket.boundAddress.socket,
            localNode: socket.boundAddress.node, timing: timing, sharesLink: true, ioFactory: { socket }
        )
    }

    private var attentionHandlers: [@Sendable (UInt16) -> Void] = []

    /// Register a listener invoked with the 16-bit `AFPUserBytes` code of each ASP `SPAttention`
    /// (`SPFunction = 8`, *Inside AppleTalk, 2nd Ed.* Ch. 11, pp. 11-35–36, Fig. 11-15) received
    /// on this session. Retransmitted ATP-ALO requests are acknowledged by `AttentionHandler` with
    /// an ATP `AttentionReply` (`userBytes = 0x00000000`) and deduplicated by `AppleTalkPacketDispatcher`.
    /// Safe to register before or after `connect()`; multiple handlers fan out in order.
    public func onAttention(_ handler: @escaping @Sendable (UInt16) -> Void) async {
        attentionHandlers.append(handler)
        if let dispatcher {
            await dispatcher.onAttention(handler)
        }
    }

    /// Called once if the open session ends without `disconnect()`: the
    /// server closed it, or it fell silent past the maintenance timeout.
    public func onSessionLoss(_ handler: @escaping @Sendable (ASPSessionLoss) -> Void) {
        lossHandler = handler
    }

    private func sessionLost(_ loss: ASPSessionLoss) {
        guard hasSession, !lost else { return }
        lost = true
        let handler = lossHandler
        lossHandler = nil
        // A command still waiting for its reply gives up at its next retry.
        if let aspClient { Task { await aspClient.markSessionEnded() } }
        handler?(loss)
    }

    private var isConnecting = false
    private var connectionGeneration: UInt64 = 0

    /// Tear everything down whatever the state: stop tickling, stop the
    /// dispatcher (pending requests end), close the IO. Sends CloseSess only
    /// if a session is open and was not lost.
    public func close() async {
        connectionGeneration &+= 1
        isConnecting = false
        let currentASP = aspClient
        let currentDispatcher = dispatcher
        let currentIO = io
        let shouldCloseSess = hasSession && !lost
        self.io = nil
        self.dispatcher = nil
        self.aspClient = nil
        self.isConnected = false
        self.hasSession = false
        self.lost = false
        self.lossHandler = nil
        if shouldCloseSess, let currentASP {
            try? await currentASP.closeSession()
        }
        await currentASP?.abandon()
        await currentDispatcher?.stop()
        await unpin()
        await currentIO?.close()
    }

    /// `close()`, after waiting (bounded) for an OpenSess this transport
    /// gave up on: a reply that still arrives opened a session on the
    /// server, which is closed from this socket first. For a failed
    /// connect; returns at once when nothing was abandoned.
    ///
    /// ``disconnect()`` may have been called before: `AFPClient` does so when a login fails.
    public func closeAfterLateReplies() async {
        await aspClient?.settleAbandonedOpenSession()
        await close()
        await lateClose?.value
    }

    /// Listens for the reply to an abandoned OpenSess after ``disconnect()``.
    private var lateClose: Task<Void, Never>?

    /// Like `close()`, but the CloseSess is sent once and not waited for.
    public func closeNow() async {
        connectionGeneration &+= 1
        isConnecting = false
        let currentASP = aspClient
        let currentDispatcher = dispatcher
        let currentIO = io
        let shouldCloseSess = hasSession && !lost
        self.io = nil
        self.dispatcher = nil
        self.aspClient = nil
        self.isConnected = false
        self.hasSession = false
        self.lost = false
        self.lossHandler = nil
        if shouldCloseSess, let currentASP {
            await currentASP.closeSessionNow()
        }
        await currentASP?.abandon()
        await currentDispatcher?.stop()
        await unpin()
        await currentIO?.close()
    }

    public func connect() async throws {
        // AppleTalk is stateless - don't recreate if already connected
        // (DSI needs reconnect after GetStatus, but AppleTalk doesn't)
        if isConnected && io != nil && dispatcher != nil && aspClient != nil {
            return
        }
        guard !isConnecting else {
            throw CancellationError()
        }
        isConnecting = true
        connectionGeneration &+= 1
        let gen = connectionGeneration
        defer {
            if connectionGeneration == gen {
                isConnecting = false
            }
        }

        let io = try ioFactory()
        // A bound socket sends and receives under its own number.
        let sourceSocket = (io as? any AppleTalkBoundSocketIO)?.boundAddress.socket ?? sourceSocket
        let dispatcher = AppleTalkPacketDispatcher(io: io, sourceSocket: sourceSocket)
        var localPinned: (any AppleTalkLinkVerifying, AppleTalkAddress)?
        let cleanupOnAbort: () async -> Void = {
            await dispatcher.stop()
            if let (verifier, addr) = localPinned {
                await verifier.unpinBinding(addr)
            }
            await io.close()
        }

        do {
            if io is any AppleTalkBoundSocketIO {
                // A node socket: the node already has its address, filters its
                // own echoes and delivers datagrams it sends itself (a server on
                // this node), so the dispatcher's self-echo filter stays off.
            } else {
                try await io.open(interface: interface, promiscuous: true)
                guard connectionGeneration == gen else {
                    await cleanupOnAbort()
                    throw CancellationError()
                }
                let localAddress: AppleTalkAddress
                if let selfAddressing = io as? any AppleTalkSelfAddressingIO,
                   let acquired = await selfAddressing.acquiredLocalAddress() {
                    // XPC/self-addressing IO already acquired and set its local address during open().
                    localAddress = acquired
                } else if serverSLS.network != 0 && !(0xFF00...0xFFFE).contains(serverSLS.network) {
                    // Target is on a numbered (routed) network: run Phase 2 extended startup
                    // so we discover A-ROUTER, acquire within THIS-NET-RANGE, and forward off-network DDP.
                    if let routed = try? await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: interface,
                        io: io,
                        replySocket: sourceSocket,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(300)
                    ) {
                        localAddress = routed.address
                    } else {
                        localAddress = (try? await AppleTalkAddressAcquirer.acquire(interface: interface, io: io))
                            ?? AppleTalkAddress(network: 0, node: localNode, socket: 0)
                        try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
                    }
                } else {
                    localAddress = (try? await AppleTalkAddressAcquirer.acquire(interface: interface, io: io))
                        ?? AppleTalkAddress(network: 0, node: localNode, socket: 0)
                    // Keep network 0 for UDP tunnel - matches Classic Mac on network 0
                    try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
                }
                guard connectionGeneration == gen else {
                    await cleanupOnAbort()
                    throw CancellationError()
                }
                await dispatcher.setLocalAddress(network: localAddress.network, node: localAddress.node)
            }
            guard connectionGeneration == gen else {
                await cleanupOnAbort()
                throw CancellationError()
            }
            await dispatcher.setServer(serverSLS)
            // Everything from the server (GetStatus and OpenSess replies, every
            // packet of the session) is accepted only from the hardware address
            // our requests go to, resolved through the table / AARP now.
            if let verifier = io as? any AppleTalkLinkVerifying {
                let target = await verifier.linkTarget(for: serverSLS)
                guard connectionGeneration == gen else {
                    await cleanupOnAbort()
                    throw CancellationError()
                }
                await dispatcher.bindServerLink(target)
                // The server's hardware address is verified (a full AARP
                // window, one consistent answer) and pinned while this session
                // lives, so table pressure cannot remove it.
                if case .hardware(let mac) = target {
                    guard await verifier.verifyBinding(serverSLS, expected: mac),
                          await verifier.pinBinding(serverSLS, mac: mac) else {
                        await cleanupOnAbort()
                        throw AppleTalkBindingError.unverified
                    }
                    localPinned = (verifier, serverSLS)
                }
            }
            guard connectionGeneration == gen else {
                await cleanupOnAbort()
                throw CancellationError()
            }

            // Register background handlers for AEP, Tickle, and CloseSession
            await dispatcher.registerBackgroundHandler(AEPHandler())
            await dispatcher.registerBackgroundHandler(TickleHandler())
            await dispatcher.registerBackgroundHandler(CloseSessionHandler())
            await dispatcher.registerBackgroundHandler(AttentionHandler())
            for attention in attentionHandlers {
                await dispatcher.onAttention(attention)
            }

            // Start the dispatcher's read loop
            await dispatcher.start()

            // Yield to let the read loop task start before sending packets
            await Task.yield()

            guard connectionGeneration == gen else {
                await cleanupOnAbort()
                throw CancellationError()
            }

            // Create ASP client using the dispatcher
            let aspClient = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: sourceSocket, timing: timing)
            await aspClient.onLoss { [weak self] loss in Task { await self?.sessionLost(loss) } }
            await dispatcher.onPeerClose { [weak self] in Task { await self?.sessionLost(.closedByServer) } }
            guard connectionGeneration == gen else {
                await aspClient.abandon()
                await cleanupOnAbort()
                throw CancellationError()
            }
            self.io = io
            self.pinned = localPinned
            self.dispatcher = dispatcher
            self.aspClient = aspClient
            self.isConnected = true
            self.lost = false
        } catch {
            await cleanupOnAbort()
            throw error
        }
    }

    /// Same as ``close()``, whether or not a session was opened: a connect that failed holds the network interface,
    /// and so does one that only asked for the server's status. `connect()` opens everything again.
    ///
    /// Unlike DSI, ASP needs no new connection between GetStatus and OpenSess (Inside AppleTalk, 2nd Ed., Ch. 11,
    /// p. 11-29), so `AFPClient` does not call this between them.
    ///
    /// A socket of a node stays open a little longer (at most 20 s) after an OpenSess that got no reply: a reply that
    /// still arrives opened a session, which has to be closed from the same socket. An interface of our own is let go
    /// at once, because the caller may want it again (a TashTalk port has one user); the server then ends such a
    /// session itself when its maintenance timer runs out.
    public func disconnect() async {
        guard sharesLink, !hasSession, let aspClient, let dispatcher, await dispatcher.hasAbandonedTransactions,
              self.aspClient === aspClient else {
            await close()
            return
        }
        let currentIO = io
        connectionGeneration &+= 1
        isConnecting = false
        self.io = nil
        self.dispatcher = nil
        self.aspClient = nil
        isConnected = false
        lost = false
        lossHandler = nil
        await unpin()
        let earlier = lateClose
        lateClose = Task {
            await aspClient.settleAbandonedOpenSession()
            await aspClient.abandon()
            await dispatcher.stop()
            await currentIO?.close()
            await earlier?.value
        }
    }

    public func getServerStatus() async throws -> Data {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        return try await aspClient.getStatus()
    }

    public func openSession() async throws {
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        try await aspClient.openSession()
        hasSession = true
        lost = false
    }

    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        // Fail fast when the server already sent SPCloseSess or the ASP maintenance timer
        // expired (Inside AppleTalk, 2nd Ed., Ch. 11, pp. 11-35–11-36) so callers such as
        // AfterTalkFS / AFPFuse can reconnect immediately without waiting for ATP retries.
        guard !lost else {
            throw AFPError.notConnected
        }
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }
        let response = try await aspClient.sendCommand(commandData)
        try checkResultCode(response.resultCode, payload: response.payload)
        return response.payload
    }

    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard !lost else {
            throw AFPError.notConnected
        }
        guard let aspClient else {
            throw AFPError.protocolError("ASP client not configured.")
        }

        // Use ASP Command (function 2) with WriteContinue flow instead of ASP Write (function 6)
        // Mac OS 9 Personal File Sharing doesn't support ASP Write function 6,
        // but it does send WriteContinue when it sees FPWrite in an ASP Command.
        let response = try await aspClient.sendCommandWithWriteData(commandData, writeData: writeData)
        try checkResultCode(response.resultCode, payload: response.payload)
        return response.payload
    }

    // MARK: - Private Helpers

    /// Check ASP result code and throw AFPError if non-zero.
    private func checkResultCode(_ resultCode: UInt32, payload: Data) throws {
        guard resultCode != 0 else { return }
        let signedCode = Int32(bitPattern: resultCode)
        throw AFPError.afpError(code: signedCode, payload: payload)
    }
}

// AURPRouterPort.swift
// AppleTalkRouter
//
// AURP exterior router port (UDP sockets off WASI, in-memory wire links everywhere).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
public import AppleTalkCore

/// A router port that leads through an AURP tunnel (RFC 1504) to another router.
///
/// The tunnel uses UDP 387, or `AURPLoopbackWireLink` in tests and `WASIAURPUDPWireLink` in the browser.
public actor AURPRouterPort: RouterPort {
    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { true }
    public nonisolated var supportsMulticast: Bool { false }

    private let customLink: (any AURPWireLink)?
    private let passiveOnly: Bool
    private let handshakeTimeout: Duration
    private let tickleInterval: Duration
    private let lastHeardTimeout: Duration
    /// How often a port without a connection opens its link again, or looks its peer up again.
    private let retryInterval: Duration

    private var link: (any AURPWireLink)?
    private var localDI: AURPDomainIdentifier = .null
    private var peerDI: AURPDomainIdentifier = .null
    private var address: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0)

    private var isOpen = false
    /// Whether any peer may connect (`listen`).
    private var awaitsPeer = false
    private var follower: Task<Void, Never>?
    /// Why the link can't be opened.
    private var problem: String?
    /// Both RFC 1504 connections with the peer, their timers, and the routes and zones it sent.
    private var session: AURPPeerSession?

    private var rxTask: Task<Void, Never>?
    private var timer = AURPSessionTimer()
    private var rxContinuation: AsyncStream<Data>.Continuation?
    /// Runs for ``handshakeTimeout`` after the start, then warns if the peer has not answered.
    private var answerCheck: Task<Void, Never>?
    /// Resumed when the peer's first routes and zones are known, or ``answerCheck`` ends.
    private var routeWaiters: [CheckedContinuation<Void, Never>] = []

    /// Reports that may go to the router at once: this many, and one more every second.
    private static let reportBurst = 10.0
    private var reportCredit = AURPRouterPort.reportBurst
    private var creditUpdatedAt = ContinuousClock.now
    private var lateReport: Task<Void, Never>?

    private var onPacketCallback: (@Sendable (IncomingRouterPacket) -> Void)?
    private var onExteriorEventCallback: (@Sendable (ExteriorPortRoutingEvent) async -> Void)?
    private var exportProvider: (@Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]]))?

    public init(
        config: RouterPortConfig,
        link: (any AURPWireLink)? = nil,
        passiveOnly: Bool = false,
        handshakeTimeout: Duration = .seconds(3),
        tickleInterval: Duration = .seconds(30),
        lastHeardTimeout: Duration = .seconds(AURPConstants.defaultLastHeardTimeoutSeconds),
        retryInterval: Duration = .seconds(15)
    ) {
        self.id = config.id
        self.config = config
        self.customLink = link
        self.passiveOnly = passiveOnly
        self.handshakeTimeout = handshakeTimeout
        self.tickleInterval = tickleInterval
        self.lastHeardTimeout = lastHeardTimeout
        self.retryInterval = retryInterval
    }

    private var isOpening = false
    private var openGeneration: UInt64 = 0

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }
        guard !isOpening else { throw AURPError.notOpen }
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }

        self.onPacketCallback = onPacket
        self.onExteriorEventCallback = onExteriorEvent
        self.exportProvider = exportRoutesAndZones

        let parsed = AURPConstants.parseSpec(config.interface)
        let peerHost = parsed?.peerHost ?? config.interface
        let wireLink: any AURPWireLink
        if let customLink {
            wireLink = customLink
        } else {
            wireLink = try AURPWireLinkRegistry.makeDefault(
                peerHost: peerHost,
                peerPort: parsed?.peerPort ?? AURPConstants.defaultPort,
                localPort: config.localPort,
                onlyListens: passiveOnly
            )
        }
        self.awaitsPeer = AURPConstants.isWildcardPeer(peerHost)

        // A name server that does not answer must not hold up the other ports.
        if !wireLink.looksUpPeer { await openLink(wireLink) }
        guard openGeneration == gen else { throw AURPError.notOpen }
        self.isOpen = true
        if let output = session?.start(now: .now) {
            await apply(output)
        }
        guard openGeneration == gen else { throw AURPError.notOpen }
        follower = Task { [weak self, retryInterval] in
            if wireLink.looksUpPeer { await self?.connect(wireLink) }
            while (try? await Task.sleep(for: retryInterval)) != nil { await self?.connect(wireLink) }
        }
        // The peer's routes come as events whenever it answers. Waiting here would hold up the other ports.
        if !passiveOnly && !awaitsPeer, session?.isZoneDiscoveryComplete != true {
            answerCheck = Task { [weak self, handshakeTimeout] in
                // Cancelled when there is nothing to wait for anymore.
                guard (try? await Task.sleep(for: handshakeTimeout)) != nil, !Task.isCancelled else { return }
                await self?.warnWithoutAnswer()
            }
        }
        return address
    }

    /// Opens the link if that failed before, or looks for a new address of a peer that is not connected.
    private func connect(_ wireLink: any AURPWireLink) async {
        guard isOpen, !Task.isCancelled else { return }
        let output: AURPPeerSession.Output?
        if let session {
            guard !(passiveOnly ? session.isSenderOpen : session.isReceiverOpen),
                  let moved = await wireLink.lookUpPeerAgain() else { return }
            portLogger.info("The peer of AURP router port '\(id)' has another address now")
            output = self.session?.movePeer(to: moved, now: .now)
        } else {
            await openLink(wireLink)
            output = session?.start(now: .now)
        }
        if isOpen, let output { await apply(output) }
    }

    /// Opens the link and prepares the session. If that fails, the router shows why, and the port tries again later:
    /// one tunnel without a network must not stop a router from serving its cables.
    private func openLink(_ wireLink: any AURPWireLink) async {
        let gen = openGeneration
        let (stream, cont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(RouterPortLimits.receiveQueue))
        let ids: (localDI: AURPDomainIdentifier, peerDI: AURPDomainIdentifier)
        do {
            ids = try await wireLink.open { data in
                cont.yield(data)
            }
        } catch {
            cont.finish()
            guard openGeneration == gen else { return }
            #if os(WASI) // FoundationEssentials has no localizedDescription
            await report(problem: "\(error)")
            #else
            await report(problem: error.localizedDescription)
            #endif
            return
        }
        guard openGeneration == gen else {
            cont.finish()
            await wireLink.close()
            return
        }

        self.rxContinuation = cont
        self.link = wireLink
        self.localDI = ids.localDI
        self.peerDI = ids.peerDI
        self.session = AURPPeerSession(
            configuration: AURPPeerSession.Configuration(
                initiates: !passiveOnly,
                awaitsPeer: awaitsPeer,
                handshakeTimeout: handshakeTimeout,
                tickleInterval: tickleInterval,
                lastHeardTimeout: lastHeardTimeout
            ),
            localDI: localDI,
            peerDI: peerDI,
            now: .now
        )
        self.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handleWirePacket(raw)
            }
        }
        await report(problem: nil)
    }

    private func report(problem new: String?) async {
        guard new != problem else { return }
        problem = new
        if let new {
            portLogger.warning("AURP router port '\(id)' can't connect and keeps trying: \(new)")
        }
        await onExteriorEventCallback?(.problemChanged(portID: id, problem: new))
    }

    public func updateAddress(network: UInt16, node: UInt8) async throws {
        self.address = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    public func currentAddress() async -> AppleTalkAddress {
        address
    }

    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen, let link else { throw AURPError.notOpen }
        let ddpBytes = DDPHelper.buildLongHeader(
            destination: datagram.destination,
            source: datagram.source,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum
        )
        let pkt = AURPPacket.appleTalkDDP(
            destinationDI: session?.peerDI ?? peerDI,
            sourceDI: session?.localDI ?? localDI,
            ddpBytes: ddpBytes
        )
        try await link.send(pkt.encode())
    }

    public func pushExteriorUpdate(_ events: [AURPEventTuple]) async {
        guard isOpen, let output = session?.push(events, now: .now) else { return }
        await apply(output)
    }

    public func close() async {
        openGeneration &+= 1
        isOpening = false
        let wasOpen = isOpen
        let activeLink = link
        // AIR 3.0.1 CODE:3 (0x3b74): Router-Down (errorCode = -1 normalClose) on every open connection.
        let farewells = session?.shutdown() ?? []

        isOpen = false
        session = nil
        link = nil
        problem = nil
        follower?.cancel()
        follower = nil
        lateReport?.cancel()
        lateReport = nil
        answerCheck?.cancel()
        endRouteWait()

        timer.cancel()
        rxTask?.cancel()
        rxTask = nil
        rxContinuation?.finish()
        rxContinuation = nil

        if wasOpen, let activeLink {
            for packet in farewells {
                try? await activeLink.send(packet.encode())
            }
        }

        if let activeLink {
            await activeLink.close()
        }
    }

    // MARK: - Session Driving & Packet Handling

    public func waitForFirstRoutes() async {
        guard answerCheck != nil, session?.isZoneDiscoveryComplete != true else { return }
        await withCheckedContinuation { routeWaiters.append($0) }
    }

    private func endRouteWait() {
        answerCheck = nil
        for waiter in routeWaiters { waiter.resume() }
        routeWaiters = []
    }

    private func warnWithoutAnswer() {
        endRouteWait()
        guard isOpen, session?.isReceiverOpen != true else { return }
        portLogger.warning("AURP router port '\(id)' got no answer from its peer yet; it keeps trying")
    }

    /// Transmit what the session produced, report route changes to the router and re-arm the timer.
    private func apply(_ output: AURPPeerSession.Output) async {
        for packet in output.packets {
            try? await link?.send(packet.encode())
        }
        var tableChanged = false
        for event in output.events {
            switch event {
            case .routesSynced, .routesChanged, .zonesChanged:
                tableChanged = true
            case .receiverLost:
                portLogger.warning("AURP router port '\(id)' lost its peer; its routes were removed")
                tableChanged = false
                await onExteriorEventCallback?(.peerDisconnected(portID: id))
            case .receiverRejected(let code):
                portLogger.warning("AURP router port '\(id)' was refused by its peer (error \(code))")
            case .peerReleased:
                await link?.releaseLearnedPeer()
            case .receiverOpened, .tickleAcked:
                break
            }
        }
        // A partial table would withdraw the routes that have not arrived yet.
        if tableChanged, session?.initialRoutesComplete == true {
            await reportTable(at: .now)
        }
        if answerCheck != nil, session?.isZoneDiscoveryComplete == true {
            if lateReport != nil { await sendReport() }
            answerCheck?.cancel()
            endRouteWait()
        }
        armTimer()
    }

    /// Gives the router the peer's table: at once, or with other changes a little later when the peer has sent many.
    /// Each report makes the router go through the whole table and tell every cable.
    private func reportTable(at now: ContinuousClock.Instant) async {
        reportCredit = min(Self.reportBurst, reportCredit + (now - creditUpdatedAt) / .seconds(1))
        creditUpdatedAt = now
        guard reportCredit < 1 else {
            reportCredit -= 1
            return await sendReport()
        }
        guard lateReport == nil else { return }
        lateReport = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            await self?.sendReport()
        }
    }

    private func sendReport() async {
        lateReport?.cancel()
        lateReport = nil
        guard isOpen, let session, session.initialRoutesComplete else { return }
        await onExteriorEventCallback?(.routesSynced(
            portID: id,
            routes: session.routes.values.sorted { $0.rangeStart < $1.rangeStart },
            zonesByNetwork: session.zones
        ))
    }

    /// Arrange for the session's next deadline.
    private func armTimer() {
        timer.arm(for: isOpen ? session?.nextDeadline : nil) { [weak self] in
            await self?.timerFired()
        }
    }

    private func timerFired() async {
        timer.fired()
        guard isOpen, let output = session?.tick(now: .now) else { return }
        await apply(output)
    }

    private func handleWirePacket(_ raw: Data) async {
        guard isOpen, let packet = AURPPacket.decode(raw) else { return }
        session?.adoptPeerIdentifier(from: packet)

        switch packet.body {
        case .appleTalkDDP:
            guard let datagram = AURPPeerSession.decodeTunneledDDP(packet) else { return }
            onPacketCallback?(IncomingRouterPacket(
                portID: id,
                datagram: datagram,
                sourceLinkAddress: nil,
                wasBroadcastOrMulticast: false
            ))

        case .routing(let header, let command):
            var exports = AURPPeerSession.Exports()
            if AURPPeerSession.needsExports(header: header, command: command), let exportProvider {
                let current = await exportProvider()
                exports = AURPPeerSession.Exports(routes: current.routes, zones: current.zones)
            }
            guard isOpen, let output = session?.receive(
                header: header, command: command, exports: exports, now: .now
            ) else { return }
            await apply(output)
        }
    }
}

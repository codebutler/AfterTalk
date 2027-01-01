// DDPHandler.swift
// AfterTalkHelper
//
// XPC handler for DDP (Datagram Delivery Protocol) I/O operations.
// Manages a single EtherTalk interface binding and delivers raw DDP packets
// to the client. All higher-level protocols (ATP, ASP, NBP) are handled client-side.

import Foundation
import AppleTalkCore
import Shared
import Logging

/// Tracks active `(network, node)` EtherTalk bindings per interface across concurrent
/// `AfterTalkHelper` XPC connections so co-located services (e.g., AFP File Sharing and
/// Apple II NetBoot AFP on socket 250) never collide on the same AppleTalk node address.
final class HelperAddressRegistry: @unchecked Sendable {
    struct NodeKey: Hashable, Sendable {
        let network: UInt16
        let node: UInt8
    }

    static let shared = HelperAddressRegistry()

    private let lock = NSLock()
    private var activeByInterface: [String: Set<NodeKey>] = [:]

    /// Returns `true` when `(network, node)` is not currently reserved on `interface`.
    func isAvailable(interface: String, network: UInt16, node: UInt8) -> Bool {
        lock.withLock {
            !(activeByInterface[interface]?.contains(NodeKey(network: network, node: node)) ?? false)
        }
    }

    /// Atomically reserves `(network, node)` on `interface` if free. Returns `false` on collision.
    func tryReserve(interface: String, network: UInt16, node: UInt8) -> Bool {
        lock.withLock {
            let key = NodeKey(network: network, node: node)
            if activeByInterface[interface]?.contains(key) == true {
                return false
            }
            activeByInterface[interface, default: []].insert(key)
            return true
        }
    }

    /// Releases a previously reserved `(network, node)` on `interface`.
    func release(interface: String, network: UInt16, node: UInt8) {
        lock.withLock {
            let key = NodeKey(network: network, node: node)
            activeByInterface[interface]?.remove(key)
            if activeByInterface[interface]?.isEmpty == true {
                activeByInterface.removeValue(forKey: interface)
            }
        }
    }
}

/// Handles DDP I/O for a single XPC connection
final class DDPHandler: NSObject, AfterTalkDDPProtocol, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.ddp")

    private let onBound: (@Sendable (String, String) -> Void)?
    private let onUnbound: (@Sendable () -> Void)?
    private let addressRegistry: HelperAddressRegistry

    /// All mutable binding state, protected exclusively by `lock`
    private var io: (any AppleTalkDatagramIO)?
    private var boundInterface: String?
    private var boundSocket: UInt8 = 0
    private var localAddress: AppleTalkAddress?
    private var isBound = false
    private var receivedPackets: [XPCDDPPacket] = []
    private var pendingRecv: (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?
    private var readTask: Task<Void, Never>?

    private let lock = NSLock()

    init(
        onBound: (@Sendable (String, String) -> Void)? = nil,
        onUnbound: (@Sendable () -> Void)? = nil,
        addressRegistry: HelperAddressRegistry = .shared
    ) {
        self.onBound = onBound
        self.onUnbound = onUnbound
        self.addressRegistry = addressRegistry
        super.init()
    }

    deinit {
        let released = lock.withLock { () -> (String, AppleTalkAddress)? in
            guard let iface = boundInterface, let addr = localAddress else { return nil }
            boundInterface = nil
            localAddress = nil
            return (iface, addr)
        }
        if let (iface, addr) = released {
            addressRegistry.release(interface: iface, network: addr.network, node: addr.node)
        }
    }

    // MARK: - AfterTalkDDPProtocol

    private var generation: UInt64 = 0

    func bind(interface: String, socket: UInt8, reply: @escaping @Sendable (XPCDDPBindResult?, (any Error)?) -> Void) {
        logger.info("DDP bind: interface=\(interface) socket=\(socket)")

        let (gen, oldTask, oldIO, oldReservation) = lock.withLock {
            () -> (UInt64, Task<Void, Never>?, (any AppleTalkDatagramIO)?, (String, AppleTalkAddress)?) in
            self.generation &+= 1
            let task = self.readTask
            let io = self.io
            let reservation = self.boundInterface.flatMap { iface in
                self.localAddress.map { (iface, $0) }
            }
            self.readTask = nil
            self.io = nil
            self.boundInterface = nil
            self.localAddress = nil
            self.isBound = false
            self.receivedPackets.removeAll()
            return (self.generation, task, io, reservation)
        }
        if let (oldIface, oldAddr) = oldReservation {
            addressRegistry.release(interface: oldIface, network: oldAddr.network, node: oldAddr.node)
        }

        Task {
            do {
                oldTask?.cancel()
                if let oldIO {
                    await oldIO.close()
                }
                guard self.lock.withLock({ self.generation == gen }) else {
                    reply(nil, DDPHandlerError.unbound)
                    return
                }

                let etherIO = LocalAppleTalkService()
                try await etherIO.open(interface: interface, promiscuous: true)
                guard self.lock.withLock({ self.generation == gen }) else {
                    await etherIO.close()
                    reply(nil, DDPHandlerError.unbound)
                    return
                }
                // Phase 2 startup: acquire provisional address, probe for A-ROUTER, and
                // re-acquire inside THIS-NET-RANGE while avoiding (network, node) pairs already
                // reserved by concurrent XPC helper bindings on the same interface.
                let registry = self.addressRegistry
                var reservedRouted: (address: AppleTalkAddress, discovery: AppleTalkZoneDiscoveryResult)?
                do {
                    for _ in 0..<5 {
                        let candidate = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                            interface: interface,
                            io: etherIO,
                            replySocket: socket,
                            fetchZoneList: false,
                            probeTimeout: .milliseconds(250),
                            isAddressAvailable: { net, node in
                                registry.isAvailable(interface: interface, network: net, node: node)
                            }
                        )
                        if registry.tryReserve(
                            interface: interface,
                            network: candidate.address.network,
                            node: candidate.address.node
                        ) {
                            reservedRouted = candidate
                            break
                        }
                    }
                    guard reservedRouted != nil else {
                        throw AppleTalkIOError.addressAcquisitionFailed
                    }
                } catch {
                    await etherIO.close()
                    throw error
                }
                guard let routed = reservedRouted else {
                    await etherIO.close()
                    throw AppleTalkIOError.addressAcquisitionFailed
                }
                let localAddress = routed.address
                let io: any AppleTalkDatagramIO = etherIO

                let installed: Bool = self.lock.withLock {
                    guard self.generation == gen else { return false }
                    self.io = io
                    self.boundInterface = interface
                    self.boundSocket = socket
                    self.localAddress = localAddress
                    self.isBound = true
                    return true
                }
                guard installed else {
                    registry.release(interface: interface, network: localAddress.network, node: localAddress.node)
                    await io.close()
                    reply(nil, DDPHandlerError.unbound)
                    return
                }

                // Start read loop bound to this generation
                self.startReadLoop(generation: gen)

                let result = XPCDDPBindResult(
                    network: localAddress.network,
                    node: localAddress.node,
                    socket: socket,
                    zoneName: routed.discovery.myZone
                )
                self.onBound?("ethertalk", "\(interface) (\(localAddress.network).\(localAddress.node))")
                self.logger.info("DDP bound (EtherTalk): \(localAddress.network).\(localAddress.node).\(socket)")
                reply(result, nil)
            } catch {
                self.logger.error("DDP bind failed: \(error)")
                reply(nil, error)
            }
        }
    }

    func sendPacket(dest: XPCDDPAddress, ddpType: UInt8, data: Data, reply: @escaping @Sendable ((any Error)?) -> Void) {
        let state = lock.withLock { () -> (any AppleTalkDatagramIO, UInt8)? in
            guard isBound, let io else { return nil }
            return (io, boundSocket)
        }
        guard let (io, sourceSocket) = state else {
            reply(DDPHandlerError.notBound)
            return
        }

        let destination = AppleTalkAddress(network: dest.network, node: dest.node, socket: dest.socket)

        Task {
            do {
                try await io.sendDDP(
                    destination: destination,
                    sourceSocket: sourceSocket,
                    protocolType: ddpType,
                    payload: data
                )
                reply(nil)
            } catch {
                reply(error)
            }
        }
    }

    func sendPackets(dest: XPCDDPAddress, ddpType: UInt8, payloads: [Data], reply: @escaping @Sendable ((any Error)?) -> Void) {
        let state = lock.withLock { () -> (any AppleTalkDatagramIO, UInt8)? in
            guard isBound, let io else { return nil }
            return (io, boundSocket)
        }
        guard let (io, sourceSocket) = state else {
            reply(DDPHandlerError.notBound)
            return
        }

        let destination = AppleTalkAddress(network: dest.network, node: dest.node, socket: dest.socket)

        Task {
            do {
                try await io.sendDDPBatch(
                    destination: destination,
                    sourceSocket: sourceSocket,
                    protocolType: ddpType,
                    payloads: payloads
                )
                reply(nil)
            } catch {
                reply(error)
            }
        }
    }

    func recvPacket(reply: @escaping @Sendable (XPCDDPPacket?, (any Error)?) -> Void) {
        var packetToDeliver: XPCDDPPacket?
        var errorToDeliver: (any Error)?

        lock.lock()
        if !receivedPackets.isEmpty {
            packetToDeliver = receivedPackets.removeFirst()
        } else if !isBound {
            errorToDeliver = DDPHandlerError.notBound
        } else if pendingRecv != nil {
            errorToDeliver = DDPHandlerError.recvAlreadyPending
        } else {
            pendingRecv = reply
        }
        lock.unlock()

        if let packet = packetToDeliver {
            reply(packet, nil)
        } else if let error = errorToDeliver {
            reply(nil, error)
        }
    }

    func unbind(reply: @escaping @Sendable ((any Error)?) -> Void) {
        logger.info("DDP unbind")

        let (taskToCancel, ioToClose, pending, reservation) = self.lock.withLock {
            () -> (Task<Void, Never>?, (any AppleTalkDatagramIO)?, (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?, (String, AppleTalkAddress)?) in
            self.generation &+= 1
            let task = self.readTask
            let io = self.io
            let recv = self.pendingRecv
            let res = self.boundInterface.flatMap { iface in
                self.localAddress.map { (iface, $0) }
            }
            self.readTask = nil
            self.io = nil
            self.boundInterface = nil
            self.isBound = false
            self.localAddress = nil
            self.pendingRecv = nil
            self.receivedPackets.removeAll()
            return (task, io, recv, res)
        }
        if let (iface, addr) = reservation {
            self.addressRegistry.release(interface: iface, network: addr.network, node: addr.node)
        }

        Task {
            taskToCancel?.cancel()
            if let ioToClose {
                await ioToClose.close()
            }

            self.onUnbound?()
            pending?(nil, DDPHandlerError.unbound)
            reply(nil)
        }
    }

    // MARK: - Read Loop

    private func startReadLoop(generation gen: UInt64) {
        let task = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                let snapshot = self.lock.withLock { () -> (any AppleTalkDatagramIO, AppleTalkAddress)? in
                    guard self.generation == gen, self.isBound, let io = self.io, let local = self.localAddress else { return nil }
                    return (io, AppleTalkAddress(network: local.network, node: local.node, socket: self.boundSocket))
                }
                guard let (io, boundAddress) = snapshot else { break }

                do {
                    if let datagram = try await io.readDDP() {
                        guard self.lock.withLock({ self.generation == gen }) else { break }
                        // Inside AppleTalk, 2nd Ed., Ch. 4 & Ch. 7: deliver broadcasts and routed
                        // NBP lookups, and filter unicast datagrams by destination network, node,
                        // and bound socket so multiple XPC bindings on the same socket at different
                        // nodes never cross-receive unicast traffic.
                        guard AppleTalkSocketHost.acceptsSingleSocket(datagram, at: boundAddress) else {
                            continue
                        }

                        let packet = XPCDDPPacket(
                            sourceNetwork: datagram.sourceNet,
                            sourceNode: datagram.sourceNode,
                            sourceSocket: datagram.sourceSocket,
                            ddpType: datagram.protocolType,
                            data: datagram.payload,
                            linkSource: datagram.linkSource.map { Data($0) }
                        )

                        self.deliverPacket(packet, generation: gen)
                    }
                } catch {
                    if !Task.isCancelled {
                        self.logger.error("DDP read error (stopping): \(error)")
                    }
                    let (stillCurrent, pending, reservation) = self.lock.withLock {
                        () -> (Bool, (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?, (String, AppleTalkAddress)?) in
                        guard self.generation == gen else { return (false, nil, nil) }
                        self.isBound = false
                        let res = self.boundInterface.flatMap { iface in
                            self.localAddress.map { (iface, $0) }
                        }
                        self.boundInterface = nil
                        self.localAddress = nil
                        let recv = self.pendingRecv
                        self.pendingRecv = nil
                        return (true, recv, res)
                    }
                    if let (iface, addr) = reservation {
                        self.addressRegistry.release(interface: iface, network: addr.network, node: addr.node)
                    }
                    if stillCurrent {
                        self.onUnbound?()
                        pending?(nil, error)
                    }
                    break
                }
            }
        }
        let keepTask: Bool = lock.withLock {
            guard self.generation == gen else { return false }
            self.readTask = task
            return true
        }
        if !keepTask {
            task.cancel()
        }
    }

    private func deliverPacket(_ packet: XPCDDPPacket, generation gen: UInt64) {
        let pending = lock.withLock { () -> (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)? in
            guard self.generation == gen else { return nil }
            if let pending = pendingRecv {
                pendingRecv = nil
                return pending
            }
            if receivedPackets.count < 1000 {
                receivedPackets.append(packet)
            }
            return nil
        }
        pending?(packet, nil)
    }
}

// MARK: - Errors

enum DDPHandlerError: Error, LocalizedError {
    case notBound
    case unbound
    case recvAlreadyPending

    var errorDescription: String? {
        switch self {
        case .notBound:
            return "DDP: Not bound to interface"
        case .unbound:
            return "DDP: Socket unbound"
        case .recvAlreadyPending:
            return "DDP: Another recv() is already pending"
        }
    }
}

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
import Utilities

/// Tracks active `(network, node)` EtherTalk bindings per interface across concurrent
/// `AfterTalkHelper` XPC connections so co-located services (e.g., AFP File Sharing and
/// Apple II NetBoot AFP on socket 250) never collide on the same AppleTalk node address.
final class HelperAddressRegistry: Sendable {
    /// An AppleTalk node address.
    struct NodeKey: Hashable, Sendable {
        let network: UInt16
        let node: UInt8
    }

    static let shared = HelperAddressRegistry()

    private let activeByInterface = Locked([String: Set<NodeKey>]())

    /// Returns `true` when `(network, node)` is not currently reserved on `interface`.
    func isAvailable(interface: String, network: UInt16, node: UInt8) -> Bool {
        activeByInterface.withLock { active in
            !(active[interface]?.contains(NodeKey(network: network, node: node)) ?? false)
        }
    }

    /// Atomically reserves `(network, node)` on `interface` if free. Returns `false` on collision.
    func tryReserve(interface: String, network: UInt16, node: UInt8) -> Bool {
        activeByInterface.withLock { active in
            let key = NodeKey(network: network, node: node)
            if active[interface]?.contains(key) == true {
                return false
            }
            active[interface, default: []].insert(key)
            return true
        }
    }

    /// Releases a previously reserved `(network, node)` on `interface`.
    func release(interface: String, network: UInt16, node: UInt8) {
        activeByInterface.withLock { active in
            let key = NodeKey(network: network, node: node)
            active[interface]?.remove(key)
            if active[interface]?.isEmpty == true {
                active.removeValue(forKey: interface)
            }
        }
    }
}

/// Sends and receives DDP packets for one XPC connection.
final class DDPHandler: NSObject, AfterTalkDDPProtocol, Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.ddp")

    private let onBound: (@Sendable (String, String) -> Void)?
    private let onUnbound: (@Sendable () -> Void)?
    private let addressRegistry: HelperAddressRegistry

    private struct State {
        /// Counts `bind` and `unbind` calls, so that an old binding can't change a newer one.
        var generation: UInt64 = 0
        var io: (any AppleTalkDatagramIO)?
        var boundInterface: String?
        var boundSocket: UInt8 = 0
        var localAddress: AppleTalkAddress?
        var isBound = false
        var receivedPackets: [XPCDDPPacket] = []
        var pendingRecv: (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?
        var readTask: Task<Void, Never>?

        /// The address that is reserved for the binding.
        var reservation: (String, AppleTalkAddress)? {
            guard let boundInterface, let localAddress else { return nil }
            return (boundInterface, localAddress)
        }
    }

    private let state = Locked(State())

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
        if let (iface, addr) = state.withLock({ $0.reservation }) {
            addressRegistry.release(interface: iface, network: addr.network, node: addr.node)
        }
    }

    // MARK: - AfterTalkDDPProtocol

    func bind(interface: String, socket: UInt8, reply: @escaping @Sendable (XPCDDPBindResult?, (any Error)?) -> Void) {
        logger.info("DDP bind: interface=\(interface) socket=\(socket)")

        let (gen, oldTask, oldIO, oldReservation) = state.withLock {
            state -> (UInt64, Task<Void, Never>?, (any AppleTalkDatagramIO)?, (String, AppleTalkAddress)?) in
            state.generation &+= 1
            let task = state.readTask
            let io = state.io
            let reservation = state.reservation
            state.readTask = nil
            state.io = nil
            state.boundInterface = nil
            state.localAddress = nil
            state.isBound = false
            state.receivedPackets.removeAll()
            return (state.generation, task, io, reservation)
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
                guard state.withLock({ $0.generation == gen }) else {
                    reply(nil, DDPHandlerError.unbound)
                    return
                }

                let io = LocalAppleTalkService()
                try await io.open(interface: interface, promiscuous: true)
                guard state.withLock({ $0.generation == gen }) else {
                    await io.close()
                    reply(nil, DDPHandlerError.unbound)
                    return
                }
                let registry = self.addressRegistry
                let routed: (address: AppleTalkAddress, discovery: AppleTalkZoneDiscoveryResult)
                do {
                    routed = try await Self.reserveAddress(interface: interface, io: io, socket: socket, registry: registry)
                } catch {
                    await io.close()
                    throw error
                }
                let localAddress = routed.address

                let installed: Bool = state.withLock { state in
                    guard state.generation == gen else { return false }
                    state.io = io
                    state.boundInterface = interface
                    state.boundSocket = socket
                    state.localAddress = localAddress
                    state.isBound = true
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

    /// Phase 2 startup: acquires a provisional address, probes for A-ROUTER, and re-acquires inside
    /// THIS-NET-RANGE while avoiding (network, node) pairs already reserved by concurrent XPC helper
    /// bindings on the same interface.
    private static func reserveAddress(
        interface: String, io: LocalAppleTalkService, socket: UInt8, registry: HelperAddressRegistry
    ) async throws -> (address: AppleTalkAddress, discovery: AppleTalkZoneDiscoveryResult) {
        for _ in 0..<5 {
            let candidate = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: interface,
                io: io,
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
                return candidate
            }
        }
        throw AppleTalkIOError.addressAcquisitionFailed
    }

    func sendPacket(dest: XPCDDPAddress, ddpType: UInt8, data: Data, reply: @escaping @Sendable ((any Error)?) -> Void) {
        let bound = state.withLock { state -> (any AppleTalkDatagramIO, UInt8)? in
            guard state.isBound, let io = state.io else { return nil }
            return (io, state.boundSocket)
        }
        guard let (io, sourceSocket) = bound else {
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
        let bound = state.withLock { state -> (any AppleTalkDatagramIO, UInt8)? in
            guard state.isBound, let io = state.io else { return nil }
            return (io, state.boundSocket)
        }
        guard let (io, sourceSocket) = bound else {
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
        let result = state.withLock { state -> Result<XPCDDPPacket, any Error>? in
            if !state.receivedPackets.isEmpty { return .success(state.receivedPackets.removeFirst()) }
            if !state.isBound { return .failure(DDPHandlerError.notBound) }
            if state.pendingRecv != nil { return .failure(DDPHandlerError.recvAlreadyPending) }
            state.pendingRecv = reply
            return nil
        }
        switch result {
        case .success(let packet): reply(packet, nil)
        case .failure(let error): reply(nil, error)
        case nil: break
        }
    }

    func unbind(reply: @escaping @Sendable ((any Error)?) -> Void) {
        logger.info("DDP unbind")

        let (taskToCancel, ioToClose, pending, reservation) = state.withLock {
            state -> (Task<Void, Never>?, (any AppleTalkDatagramIO)?, (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?, (String, AppleTalkAddress)?) in
            state.generation &+= 1
            let task = state.readTask
            let io = state.io
            let recv = state.pendingRecv
            let res = state.reservation
            state.readTask = nil
            state.io = nil
            state.boundInterface = nil
            state.isBound = false
            state.localAddress = nil
            state.pendingRecv = nil
            state.receivedPackets.removeAll()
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
                let snapshot = state.withLock { state -> (any AppleTalkDatagramIO, AppleTalkAddress)? in
                    guard state.generation == gen, state.isBound, let io = state.io, let local = state.localAddress else { return nil }
                    return (io, AppleTalkAddress(network: local.network, node: local.node, socket: state.boundSocket))
                }
                guard let (io, boundAddress) = snapshot else { break }

                do {
                    if let datagram = try await io.readDDP() {
                        guard state.withLock({ $0.generation == gen }) else { break }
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
                    let (stillCurrent, pending, reservation) = state.withLock {
                        state -> (Bool, (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?, (String, AppleTalkAddress)?) in
                        guard state.generation == gen else { return (false, nil, nil) }
                        state.isBound = false
                        let res = state.reservation
                        state.boundInterface = nil
                        state.localAddress = nil
                        let recv = state.pendingRecv
                        state.pendingRecv = nil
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
        let keepTask: Bool = state.withLock { state in
            guard state.generation == gen else { return false }
            state.readTask = task
            return true
        }
        if !keepTask {
            task.cancel()
        }
    }

    private func deliverPacket(_ packet: XPCDDPPacket, generation gen: UInt64) {
        let pending = state.withLock { state -> (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)? in
            guard state.generation == gen else { return nil }
            if let pending = state.pendingRecv {
                state.pendingRecv = nil
                return pending
            }
            if state.receivedPackets.count < 1000 {
                state.receivedPackets.append(packet)
            }
            return nil
        }
        pending?(packet, nil)
    }
}

// MARK: - Errors

/// Why a DDP call of a client failed.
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

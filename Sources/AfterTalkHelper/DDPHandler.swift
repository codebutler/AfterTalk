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

/// Handles DDP I/O for a single XPC connection
final class DDPHandler: NSObject, AfterTalkDDPProtocol, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.ddp")

    private let onBound: (@Sendable (String, String) -> Void)?
    private let onUnbound: (@Sendable () -> Void)?

    /// All mutable binding state, protected exclusively by `lock`
    private var io: (any AppleTalkDatagramIO)?
    private var boundSocket: UInt8 = 0
    private var localAddress: AppleTalkAddress?
    private var isBound = false
    private var receivedPackets: [XPCDDPPacket] = []
    private var pendingRecv: (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?
    private var readTask: Task<Void, Never>?

    private let lock = NSLock()

    init(
        onBound: (@Sendable (String, String) -> Void)? = nil,
        onUnbound: (@Sendable () -> Void)? = nil
    ) {
        self.onBound = onBound
        self.onUnbound = onUnbound
        super.init()
    }

    // MARK: - AfterTalkDDPProtocol

    func bind(interface: String, socket: UInt8, reply: @escaping @Sendable (XPCDDPBindResult?, (any Error)?) -> Void) {
        logger.info("DDP bind: interface=\(interface) socket=\(socket)")

        Task {
            do {
                // Clean up any existing binding first
                let (oldTask, oldIO) = self.lock.withLock { () -> (Task<Void, Never>?, (any AppleTalkDatagramIO)?) in
                    let task = self.readTask
                    let io = self.io
                    self.readTask = nil
                    self.io = nil
                    self.isBound = false
                    self.receivedPackets.removeAll()
                    return (task, io)
                }
                oldTask?.cancel()
                if let oldIO {
                    await oldIO.close()
                }

                let etherIO = LocalAppleTalkService()
                try await etherIO.open(interface: interface, promiscuous: true)
                // Phase 2 startup: acquire provisional address, probe for A-ROUTER, and
                // re-acquire inside THIS-NET-RANGE so off-network DDP routes transparently.
                let routed = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: interface,
                    io: etherIO,
                    replySocket: socket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(250)
                )
                let localAddress = routed.address
                let io: any AppleTalkDatagramIO = etherIO

                self.lock.withLock {
                    self.io = io
                    self.boundSocket = socket
                    self.localAddress = localAddress
                    self.isBound = true
                }

                // Start read loop
                self.startReadLoop()

                let result = XPCDDPBindResult(
                    network: localAddress.network,
                    node: localAddress.node,
                    socket: socket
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

        Task {
            let (taskToCancel, ioToClose, pending) = self.lock.withLock {
                () -> (Task<Void, Never>?, (any AppleTalkDatagramIO)?, (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)?) in
                let task = self.readTask
                let io = self.io
                let recv = self.pendingRecv
                self.readTask = nil
                self.io = nil
                self.isBound = false
                self.localAddress = nil
                self.pendingRecv = nil
                self.receivedPackets.removeAll()
                return (task, io, recv)
            }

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

    private func startReadLoop() {
        let task = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                let snapshot = self.lock.withLock { () -> (any AppleTalkDatagramIO, UInt8)? in
                    guard self.isBound, let io = self.io else { return nil }
                    return (io, self.boundSocket)
                }
                guard let (io, boundSocket) = snapshot else { break }

                do {
                    if let datagram = try await io.readDDP() {
                        // Filter to our bound socket
                        guard datagram.destinationSocket == boundSocket ||
                              datagram.destinationNode == 0xFF else {
                            continue
                        }

                        let packet = XPCDDPPacket(
                            sourceNetwork: datagram.sourceNet,
                            sourceNode: datagram.sourceNode,
                            sourceSocket: datagram.sourceSocket,
                            ddpType: datagram.protocolType,
                            data: datagram.payload
                        )

                        self.deliverPacket(packet)
                    }
                } catch {
                    if !Task.isCancelled {
                        self.logger.error("DDP read error (stopping): \(error)")
                    }
                    let pending = self.lock.withLock { () -> (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)? in
                        self.isBound = false
                        let recv = self.pendingRecv
                        self.pendingRecv = nil
                        return recv
                    }
                    self.onUnbound?()
                    pending?(nil, error)
                    break
                }
            }
        }
        lock.withLock {
            self.readTask = task
        }
    }

    private func deliverPacket(_ packet: XPCDDPPacket) {
        let pending = lock.withLock { () -> (@Sendable (XPCDDPPacket?, (any Error)?) -> Void)? in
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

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

    /// The raw AppleTalk datagram I/O service
    private var io: AppleTalkDatagramIO?

    /// Bound socket number
    private var boundSocket: UInt8 = 0

    /// Local address acquired via AARP
    private var localAddress: AppleTalkAddress?

    /// Whether we're bound
    private var isBound = false

    /// Queue of received packets waiting to be delivered via recv()
    private var receivedPackets: [XPCDDPPacket] = []

    /// Pending recv() reply callback
    private var pendingRecv: (@Sendable (XPCDDPPacket?, Error?) -> Void)?

    /// Lock for thread-safe access to packet queue and pending recv
    private let lock = NSLock()

    /// Read loop task
    private var readTask: Task<Void, Never>?

    // MARK: - AfterTalkDDPProtocol

    func bind(interface: String, socket: UInt8, reply: @escaping (XPCDDPBindResult?, Error?) -> Void) {
        logger.info("DDP bind: interface=\(interface) socket=\(socket)")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (XPCDDPBindResult?, Error?) -> Void).self)

        Task {
            do {
                let io = LocalAppleTalkService()
                try await io.open(interface: interface, promiscuous: true)

                // Acquire local AppleTalk address via AARP
                let localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
                try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)

                self.io = io
                self.boundSocket = socket
                self.localAddress = localAddress
                self.isBound = true

                // Start read loop
                self.startReadLoop()

                let result = XPCDDPBindResult(
                    network: localAddress.network,
                    node: localAddress.node,
                    socket: socket
                )
                self.logger.info("DDP bound: \(localAddress.network).\(localAddress.node).\(socket)")
                sendableReply(result, nil)
            } catch {
                self.logger.error("DDP bind failed: \(error)")
                sendableReply(nil, error)
            }
        }
    }

    func sendPacket(dest: XPCDDPAddress, ddpType: UInt8, data: Data, reply: @escaping (Error?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)

        guard let io = io, isBound else {
            sendableReply(DDPHandlerError.notBound)
            return
        }

        let destination = AppleTalkAddress(network: dest.network, node: dest.node, socket: dest.socket)

        Task {
            do {
                try await io.sendDDP(
                    destination: destination,
                    sourceSocket: self.boundSocket,
                    protocolType: ddpType,
                    payload: data
                )
                sendableReply(nil)
            } catch {
                sendableReply(error)
            }
        }
    }

    func recvPacket(reply: @escaping (XPCDDPPacket?, Error?) -> Void) {
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (XPCDDPPacket?, Error?) -> Void).self)

        lock.lock()

        // If we have a queued packet, deliver it immediately
        if !receivedPackets.isEmpty {
            let packet = receivedPackets.removeFirst()
            lock.unlock()
            sendableReply(packet, nil)
            return
        }

        // If not bound, report error
        if !isBound {
            lock.unlock()
            sendableReply(nil, DDPHandlerError.notBound)
            return
        }

        // Only one recv() can be pending at a time
        if pendingRecv != nil {
            lock.unlock()
            sendableReply(nil, DDPHandlerError.recvAlreadyPending)
            return
        }

        // Store callback to be invoked when next packet arrives
        pendingRecv = sendableReply
        lock.unlock()
    }

    func unbind(reply: @escaping (Error?) -> Void) {
        logger.info("DDP unbind")
        let sendableReply = unsafeBitCast(reply, to: (@Sendable (Error?) -> Void).self)

        Task {
            // Stop read loop
            self.readTask?.cancel()
            self.readTask = nil

            if let io = self.io {
                await io.close()
            }
            self.io = nil
            self.isBound = false

            // Wake up any pending recv
            let pending = self.lock.withLock {
                let recv = self.pendingRecv
                self.pendingRecv = nil
                return recv
            }

            pending?(nil, DDPHandlerError.unbound)
            sendableReply(nil)
        }
    }

    // MARK: - Read Loop

    private func startReadLoop() {
        readTask = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled && self.isBound {
                do {
                    guard let io = self.io else { break }
                    if let datagram = try await io.readDDP() {
                        // Filter to our bound socket
                        guard datagram.destinationSocket == self.boundSocket ||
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
                    self.isBound = false

                    let pending = self.lock.withLock {
                        let recv = self.pendingRecv
                        self.pendingRecv = nil
                        return recv
                    }
                    pending?(nil, error)
                    break
                }
            }
        }
    }

    private func deliverPacket(_ packet: XPCDDPPacket) {
        lock.lock()

        // If there's a pending recv(), deliver immediately
        if let pending = pendingRecv {
            pendingRecv = nil
            lock.unlock()
            pending(packet, nil)
            return
        }

        // Otherwise queue it (with a reasonable limit)
        if receivedPackets.count < 1000 {
            receivedPackets.append(packet)
        }
        lock.unlock()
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

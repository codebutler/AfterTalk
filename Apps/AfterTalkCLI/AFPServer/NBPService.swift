// NBPService.swift
// AfterTalkCLI
//
// NBP (Name Binding Protocol) service for advertising the AFP server
// in the Chooser on classic Macs.

import Foundation
import AppleTalkCore
import Logging

/// Handles NBP registration and responding to lookup requests
public actor NBPService {
    private let logger = Logger(label: "com.codebutler.aftertalk.nbp")

    private let io: AppleTalkDatagramIO
    private let localAddress: AppleTalkAddress
    private let serverSocket: UInt8  // Socket where the AFP server listens

    // Registered names for this server
    private var registeredNames: [(object: String, type: String, zone: String)] = []

    private var isRunning = false
    private var readTask: Task<Void, Never>?

    public init(io: AppleTalkDatagramIO, localAddress: AppleTalkAddress, serverSocket: UInt8) {
        self.io = io
        self.localAddress = localAddress
        self.serverSocket = serverSocket
    }

    /// Register a name for NBP advertisement
    /// e.g., register(object: "MyServer", type: "AFPServer", zone: "*")
    public func register(object: String, type: String = "AFPServer", zone: String = "*") {
        registeredNames.append((object: object, type: type, zone: zone))
        logger.info("Registered NBP name: \(object):\(type)@\(zone)")
    }

    /// Start listening for NBP lookup requests
    public func start() {
        guard !isRunning else { return }
        isRunning = true

        readTask = Task { await runLoop() }
        logger.info("NBPService started on \(localAddress.network).\(localAddress.node)")
    }

    /// Stop listening
    public func stop() {
        isRunning = false
        readTask?.cancel()
        readTask = nil
        logger.info("NBPService stopped")
    }

    // MARK: - Private

    private func runLoop() async {
        while isRunning && !Task.isCancelled {
            do {
                if let datagram = try await io.readDDP() {
                    await handleDatagram(datagram)
                }
            } catch {
                if !Task.isCancelled {
                    logger.error("NBP read error: \(error)")
                }
            }
        }
    }

    private func handleDatagram(_ datagram: AppleTalkDatagram) async {
        // Only handle NBP packets (DDP type 2)
        guard datagram.protocolType == DDPConstants.protocolNBP else {
            return
        }

        // Parse as lookup request
        guard let request = NBPParser.parseLookupRequest(datagram.payload) else {
            return
        }

        logger.debug("NBP lookup: object='\(request.object)' type='\(request.type)' zone='\(request.zone)' from \(datagram.sourceNet).\(datagram.sourceNode):\(datagram.sourceSocket)")

        // Check if any of our registered names match
        var matchingTuples: [NBPTuple] = []

        for (regObject, regType, regZone) in registeredNames {
            if matches(pattern: request.object, value: regObject) &&
               matches(pattern: request.type, value: regType) &&
               matches(pattern: request.zone, value: regZone) {
                let tuple = NBPTuple(
                    network: localAddress.network,
                    node: localAddress.node,
                    socket: serverSocket,
                    object: regObject,
                    type: regType,
                    zone: regZone
                )
                matchingTuples.append(tuple)
            }
        }

        if !matchingTuples.isEmpty {
            await sendLookupReply(
                to: AppleTalkAddress(
                    network: datagram.sourceNet,
                    node: datagram.sourceNode,
                    socket: datagram.sourceSocket
                ),
                id: request.id,
                tuples: matchingTuples
            )
        }
    }

    private func matches(pattern: String, value: String) -> Bool {
        // "=" matches any single name, "*" matches any zone
        if pattern == "=" || pattern == "*" {
            return true
        }
        // Case-insensitive comparison for names
        return pattern.lowercased() == value.lowercased()
    }

    private func sendLookupReply(to destination: AppleTalkAddress, id: UInt8, tuples: [NBPTuple]) async {
        let packet = NBPBuilder.lookupReplyPacket(id: id, tuples: tuples)

        logger.debug("Sending NBP reply to \(destination.network).\(destination.node):\(destination.socket) with \(tuples.count) tuple(s)")

        do {
            try await io.sendDDP(
                destination: destination,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: packet
            )
        } catch {
            logger.error("Failed to send NBP reply: \(error)")
        }
    }
}

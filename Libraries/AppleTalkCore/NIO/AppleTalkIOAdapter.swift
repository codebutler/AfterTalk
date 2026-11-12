#if !os(WASI)
// AppleTalkIOAdapter.swift
// AppleTalkCore
//
// Adapter that wraps AppleTalkIOChannel to provide the AppleTalkDatagramIO interface.
// This allows existing code (like ASPServer) to use the new efficient I/O layer.

import Foundation
import NIOConcurrencyHelpers
import Logging
import Utilities

/// Adapter that provides AppleTalkDatagramIO interface over AppleTalkIOChannel
public final class AppleTalkIOAdapter: AppleTalkDatagramIO, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.ioadapter")
    private var channel: AppleTalkIOChannel?
    private var device: (any RawEthernetIO)?
    private var readBuffer: [AppleTalkDatagram] = []
    private let bufferLock = NIOLock()
    private var readTask: Task<Void, Never>?
    private var localAddress: AppleTalkAddress?

    public init() {}

    public func open(interface: String, promiscuous: Bool) async throws {
        logger.debug("AppleTalkIOAdapter opening on \(interface)")

        // Create raw Ethernet device via factory
        let rawDevice = try PlatformFactory.createRawEthernetDevice(
            interface: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: true
        )
        device = rawDevice
        logger.debug("Raw Ethernet device opened, fd=\(rawDevice.fileDescriptor)")

        // Get our MAC address
        let sourceMac = try PlatformFactory.macAddress(for: interface)
        logger.debug("Source MAC: \(sourceMac.hex(separator: ":"))")

        // Create the channel
        let chan = AppleTalkIOChannel(device: rawDevice, sourceMac: sourceMac)
        channel = chan

        // Start the channel first
        chan.start()
        logger.debug("AppleTalkIOChannel started")

        // Start reading into buffer
        readTask = Task { [weak self] in
            var packetCount = 0
            for await message in chan.incomingDatagrams {
                guard let self = self else { break }
                packetCount += 1
                self.logger.trace("Adapter received packet #\(packetCount): type=\(message.protocolType) to socket=\(message.destination.socket)")
                let datagram = AppleTalkDatagram(
                    sourceNet: message.source.network,
                    sourceNode: message.source.node,
                    sourceSocket: message.source.socket,
                    destinationNet: message.destination.network,
                    destinationNode: message.destination.node,
                    destinationSocket: message.destination.socket,
                    protocolType: message.protocolType,
                    payload: message.payload
                )
                self.bufferLock.withLock {
                    self.readBuffer.append(datagram)
                }
            }
            self?.logger.debug("Adapter read task ended after \(packetCount) packets")
        }
    }

    public func close() async {
        readTask?.cancel()
        readTask = nil
        channel?.stop()
        channel = nil
        device = nil
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        let address = AppleTalkAddress(network: network, node: node, socket: 0)
        localAddress = address
        channel?.setLocalAddress(address)
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard let channel = channel else {
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Channel not open"])
        }
        try await channel.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        guard let channel = channel else {
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Channel not open"])
        }
        try await channel.sendDDPBatch(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payloads: payloads
        )
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        // Try to get from buffer
        let datagram = bufferLock.withLock { () -> AppleTalkDatagram? in
            if readBuffer.isEmpty {
                return nil
            }
            return readBuffer.removeFirst()
        }

        if let datagram = datagram {
            return datagram
        }

        // If buffer empty, wait a bit for data to arrive
        // This matches the behavior of the old polling approach
        try? await Task.sleep(nanoseconds: 1_000_000)  // 1ms

        return bufferLock.withLock { () -> AppleTalkDatagram? in
            if readBuffer.isEmpty {
                return nil
            }
            return readBuffer.removeFirst()
        }
    }
}
#endif // !os(WASI)

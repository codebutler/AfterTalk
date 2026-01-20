// AppleTalkIOAdapter.swift
// AppleTalkCore
//
// Adapter that wraps AppleTalkIOChannel to provide the AppleTalkDatagramIO interface.
// This allows existing code (like ASPServer) to use the new efficient I/O layer.

import Foundation
import NIOConcurrencyHelpers
import Logging

/// Adapter that provides AppleTalkDatagramIO interface over AppleTalkIOChannel
public final class AppleTalkIOAdapter: AppleTalkDatagramIO, @unchecked Sendable {
    private let logger = Logger(label: "com.classicshare.ioadapter")
    private var channel: AppleTalkIOChannel?
    private var device: BPFDevice?
    private var readBuffer: [AppleTalkDatagram] = []
    private let bufferLock = NIOLock()
    private var readTask: Task<Void, Never>?
    private var localAddress: AppleTalkAddress?

    public init() {}

    public func open(interface: String, promiscuous: Bool) async throws {
        logger.debug("AppleTalkIOAdapter opening on \(interface)")

        // Create BPF device
        let bpf = try BPFDevice(
            interfaceName: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: true
        )
        device = bpf
        logger.debug("BPF device opened, fd=\(bpf.fileDescriptor)")

        // Get our MAC address
        let sourceMac = try getMacAddress(for: interface)
        logger.debug("Source MAC: \(sourceMac.map { String(format: "%02X", $0) }.joined(separator: ":"))")

        // Create the channel
        let chan = AppleTalkIOChannel(device: bpf, sourceMac: sourceMac)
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

    // MARK: - Private

    private func getMacAddress(for interface: String) throws -> [UInt8] {
        var ifaddrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrs) == 0, let first = ifaddrs else {
            throw NSError(domain: "AppleTalkCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to get interfaces"])
        }
        defer { freeifaddrs(ifaddrs) }

        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let addr = current {
            let name = String(cString: addr.pointee.ifa_name)
            if name == interface,
               addr.pointee.ifa_addr.pointee.sa_family == UInt8(AF_LINK) {
                let linkData = unsafeBitCast(addr.pointee.ifa_addr, to: UnsafeMutablePointer<sockaddr_dl>.self)
                let sdl = linkData.pointee
                let macLength = Int(sdl.sdl_alen)
                if macLength >= 6 {
                    var mac = [UInt8](repeating: 0, count: 6)
                    withUnsafePointer(to: sdl.sdl_data) { dataPtr in
                        dataPtr.withMemoryRebound(to: CChar.self, capacity: Int(sdl.sdl_nlen + sdl.sdl_alen)) { ptr in
                            for i in 0..<6 {
                                mac[i] = UInt8(bitPattern: ptr[Int(sdl.sdl_nlen) + i])
                            }
                        }
                    }
                    return mac
                }
            }
            current = addr.pointee.ifa_next
        }

        throw NSError(domain: "AppleTalkCore", code: 3, userInfo: [NSLocalizedDescriptionKey: "MAC address not found for \(interface)"])
    }
}

// FakeLink.swift
// TestSupport

public import AppleTalkCore
public import Foundation

/// A transport that delivers what the test gives it and records what is sent, for tests of servers and of
/// `AppleTalkSocketHost`. Its address can change at any time, as on LToUDP and TashTalk.
public actor FakeLink: AppleTalkSelfAddressingIO, AppleTalkSocketDirectReplying {
    public struct Sent: Sendable {
        public let destination: AppleTalkAddress
        public let socket: UInt8
        public let type: UInt8
        public let payload: Data
        public var hardwareAddress: [UInt8]?
    }

    public nonisolated let isNonExtendedLocalTalk: Bool
    public nonisolated let isSingleSocketBound: Bool
    private let queue = DatagramQueue(capacity: 1024)
    private var address: AppleTalkAddress?
    private var zone: String?
    private var readErrors: [any Error] = []
    private var isReading = false
    private var openGate: CheckedContinuation<Void, Never>?
    private var holdsOpen = false
    /// Nodes that do not answer, so that sending to them takes until the sender gives up.
    private var silentNodes: Set<UInt8> = []
    public private(set) var sent: [Sent] = []
    public private(set) var opens = 0
    public private(set) var closes = 0
    public private(set) var reads = 0

    public init(address: AppleTalkAddress?, localTalk: Bool = true, singleSocket: Bool = false) {
        self.address = address
        self.isNonExtendedLocalTalk = localTalk
        self.isSingleSocketBound = singleSocket
    }

    // The test's side
    public func become(network: UInt16, node: UInt8) { address = AppleTalkAddress(network: network, node: node, socket: 0) }
    public func setSilent(_ nodes: Set<UInt8>) { silentNodes = nodes }
    public func setZone(_ zone: String) { self.zone = zone }
    public func holdOpen() { holdsOpen = true }
    public var isOpening: Bool { openGate != nil }
    public func finishOpen() {
        holdsOpen = false
        openGate?.resume()
        openGate = nil
    }
    /// Lets the next reads fail. The one that waits now gets the first error.
    public func failReads(with errors: [any Error]) async {
        readErrors = errors
        // A read that has only just begun may not wait yet, and then there is nothing to end.
        while isReading, readErrors.count == errors.count, !errors.isEmpty {
            queue.reset()
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
    public nonisolated func deliver(_ datagram: AppleTalkDatagram) { queue.push(datagram) }
    public func sent(type: UInt8) -> [Sent] { sent.filter { $0.type == type } }

    // The host's side
    public func acquiredLocalAddress() -> AppleTalkAddress? { address }
    public func localZoneName() -> String? { zone }
    public func open(interface: String, promiscuous: Bool) async throws {
        opens += 1
        if holdsOpen { await withCheckedContinuation { openGate = $0 } }
    }
    public func close() { closes += 1 }
    public func setLocalAddress(network: UInt16, node: UInt8) { become(network: network, node: node) }
    public func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        if silentNodes.contains(destination.node) { try await Task.sleep(for: .seconds(600)) }
        sent.append(Sent(destination: destination, socket: sourceSocket, type: protocolType, payload: payload))
    }
    public func sendDDP(
        destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data,
        replyingTo hardwareAddress: [UInt8]
    ) {
        sent.append(Sent(
            destination: destination, socket: sourceSocket, type: protocolType, payload: payload,
            hardwareAddress: hardwareAddress
        ))
    }
    public func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for payload in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
        }
    }
    public func readDDP() async throws -> AppleTalkDatagram? {
        reads += 1
        if !readErrors.isEmpty { throw readErrors.removeFirst() }
        isReading = true
        defer { isReading = false }
        do {
            return try await queue.pop()
        } catch AppleTalkIOError.deviceClosed where !readErrors.isEmpty {
            throw readErrors.removeFirst()
        }
    }
}

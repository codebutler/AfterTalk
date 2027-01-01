// ScriptedDatagramIO.swift
// TestSupport

public import AppleTalkCore
public import Foundation

/// A transport that answers each datagram with what a closure returns, such as a scripted router.
public actor ScriptedDatagramIO: AppleTalkDatagramIO {
    public struct SentDatagram: Sendable {
        public let destination: AppleTalkAddress
        public let sourceSocket: UInt8
        public let protocolType: UInt8
        public let payload: Data
    }

    private var sent: [SentDatagram] = []
    private var incoming: [AppleTalkDatagram] = []
    private var waiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var closed = false
    private let responder: @Sendable (SentDatagram) -> [AppleTalkDatagram]

    public init(responder: @escaping @Sendable (SentDatagram) -> [AppleTalkDatagram]) {
        self.responder = responder
    }

    public func open(interface: String, promiscuous: Bool) async throws {}
    public func close() async {
        closed = true
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }
    public func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        let record = SentDatagram(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
        sent.append(record)
        let responses = responder(record)
        guard !responses.isEmpty else { return }
        if let w = waiter {
            waiter = nil
            incoming.append(contentsOf: responses.dropFirst())
            w.resume(returning: responses[0])
        } else {
            incoming.append(contentsOf: responses)
        }
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        if !incoming.isEmpty {
            return incoming.removeFirst()
        }
        if closed || Task.isCancelled {
            return nil
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if !self.incoming.isEmpty {
                    cont.resume(returning: self.incoming.removeFirst())
                    return
                }
                if self.closed || Task.isCancelled {
                    cont.resume(returning: nil)
                    return
                }
                self.waiter = cont
            }
        } onCancel: {
            Task { await self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }

    public func sentDatagrams() -> [SentDatagram] { sent }
}

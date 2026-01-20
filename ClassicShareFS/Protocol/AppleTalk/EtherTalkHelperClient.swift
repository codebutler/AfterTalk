// EtherTalkHelperClient.swift
// ClassicShareFS
//
// XPC client for elevated EtherTalk access on macOS.
// On Linux, use AFPacketDevice directly with root privileges.

#if os(macOS)
import Foundation
import AppleTalkCore

@objc(EtherTalkHelperProtocol)
protocol EtherTalkHelperProtocol {
    func open(interface: String, promiscuous: Bool, reply: @escaping (Bool, String?) -> Void)
    func close(reply: @escaping () -> Void)
    func send(frame: Data, reply: @escaping (Bool, String?) -> Void)
    func readOnce(reply: @escaping (Data?, String?) -> Void)
    func setLocalAddress(network: UInt16, node: UInt8, reply: @escaping (Bool, String?) -> Void)
    func sendDDP(
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        reply: @escaping (Bool, String?) -> Void
    )
    func readDDP(reply: @escaping (AppleTalkDatagram?, String?) -> Void)
}

actor EtherTalkHelperClient: AppleTalkDatagramIO {
    private let connection: NSXPCConnection
    private let proxy: EtherTalkHelperProtocol

    init() throws {
        connection = NSXPCConnection(serviceName: "com.classicshare.app.ethertalkhelper")
        let interface = NSXPCInterface(with: EtherTalkHelperProtocol.self)
        connection.remoteObjectInterface = interface
        connection.resume()
        guard let proxy = connection.remoteObjectProxy as? EtherTalkHelperProtocol else {
            connection.invalidate()
            throw AFPError.protocolError("EtherTalk helper not available.")
        }
        self.proxy = proxy
    }


    func open(interface: String, promiscuous: Bool = true) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AFPError.protocolError(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("EtherTalk helper not available."))
                return
            }
            proxy.open(interface: interface, promiscuous: promiscuous) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AFPError.protocolError(errorMessage ?? "Failed to open EtherTalk helper."))
                }
            }
        }
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AFPError.protocolError(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("EtherTalk helper not available."))
                return
            }
            proxy.setLocalAddress(network: network, node: node) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AFPError.protocolError(errorMessage ?? "Failed to set AppleTalk address."))
                }
            }
        }
    }

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AFPError.protocolError(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("EtherTalk helper not available."))
                return
            }
            proxy.sendDDP(
                destinationNet: destination.network,
                destinationNode: destination.node,
                destinationSocket: destination.socket,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            ) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AFPError.protocolError(errorMessage ?? "Failed to send DDP datagram."))
                }
            }
        }
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        // For XPC helper, just send each payload individually
        for payload in payloads {
            try await sendDDP(
                destination: destination,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            )
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppleTalkDatagram?, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AFPError.protocolError(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("EtherTalk helper not available."))
                return
            }
            proxy.readDDP { datagram, errorMessage in
                if let errorMessage {
                    result.fail(AFPError.protocolError(errorMessage))
                } else {
                    result.succeed(datagram)
                }
            }
        }
    }

    func close() async {
        await withCheckedContinuation { continuation in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                continuation.resume()
            } as? EtherTalkHelperProtocol
            proxy?.close {
                continuation.resume()
            }
        }
    }
}

private final class XPCContinuation<T: Sendable> {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func succeed(_ value: T) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        resumed = true
        lock.unlock()
        continuation.resume(returning: value)
    }

    func fail(_ error: Error) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        resumed = true
        lock.unlock()
        continuation.resume(throwing: error)
    }
}

/// Create an EtherTalkHelperClient for XPC-based access.
/// Only available on macOS.
public func createXPCHelperClient() throws -> AppleTalkDatagramIO {
    return try EtherTalkHelperClient()
}
#else
import Foundation
import AppleTalkCore

/// Create an EtherTalkHelperClient for XPC-based access.
/// Not available on Linux - throws an error.
public func createXPCHelperClient() throws -> AppleTalkDatagramIO {
    throw AFPError.protocolError("XPC helper is not available on Linux. Use --mode local with root privileges.")
}
#endif

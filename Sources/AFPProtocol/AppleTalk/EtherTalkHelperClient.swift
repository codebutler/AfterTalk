// EtherTalkHelperClient.swift
// ClassicShareFS
//
// XPC client for EtherTalk access via ClassicShareHelper on macOS.
// On Linux, use AFPacketDevice directly with root privileges.

#if os(macOS)
import Foundation
import AppleTalkCore
import Shared

/// XPC client that communicates with ClassicShareHelper for EtherTalk operations
actor EtherTalkHelperClient: AppleTalkDatagramIO {
    private let connection: NSXPCConnection
    private let proxy: ClassicShareHelperProtocol

    init() throws {
        connection = NSXPCConnection(serviceName: ClassicShareHelperServiceName)
        let interface = NSXPCInterface(with: ClassicShareHelperProtocol.self)
        connection.remoteObjectInterface = interface
        connection.resume()
        guard let proxy = connection.remoteObjectProxy as? ClassicShareHelperProtocol else {
            connection.invalidate()
            throw AFPError.protocolError("ClassicShareHelper not available.")
        }
        self.proxy = proxy
    }

    func open(interface: String, promiscuous: Bool = true) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AFPError.protocolError(error.localizedDescription))
            } as? ClassicShareHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("ClassicShareHelper not available."))
                return
            }
            proxy.openEtherTalk(interface: interface, promiscuous: promiscuous) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AFPError.protocolError(errorMessage ?? "Failed to open EtherTalk."))
                }
            }
        }
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AFPError.protocolError(error.localizedDescription))
            } as? ClassicShareHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("ClassicShareHelper not available."))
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
            } as? ClassicShareHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("ClassicShareHelper not available."))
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
            } as? ClassicShareHelperProtocol
            guard let proxy else {
                result.fail(AFPError.protocolError("ClassicShareHelper not available."))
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
            } as? ClassicShareHelperProtocol
            proxy?.closeEtherTalk {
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

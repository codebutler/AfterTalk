// EtherTalkHelperClient.swift
// ClassicShareCLI
//
// XPC client for elevated EtherTalk access on macOS.
// On Linux, use AFPacketDevice directly with root privileges.

#if os(macOS)
import Foundation
import AFPProtocol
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

actor EtherTalkHelperClient: AppleTalkDatagramIO, AppleTalkFrameIO {
    private let connection: NSXPCConnection
    private let proxy: EtherTalkHelperProtocol

    init() throws {
        connection = NSXPCConnection(serviceName: "com.classicshare.app.ethertalkhelper")
        let interface = NSXPCInterface(with: EtherTalkHelperProtocol.self)
        connection.remoteObjectInterface = interface
        connection.resume()
        guard let proxy = connection.remoteObjectProxy as? EtherTalkHelperProtocol else {
            connection.invalidate()
            throw AppleTalkDiscoveryError.notAvailable("EtherTalk helper not available.")
        }
        self.proxy = proxy
    }


    func open(interface: String, promiscuous: Bool = true) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AppleTalkDiscoveryError.notAvailable(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AppleTalkDiscoveryError.notAvailable("EtherTalk helper not available."))
                return
            }
            proxy.open(interface: interface, promiscuous: promiscuous) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AppleTalkDiscoveryError.notAvailable(errorMessage ?? "Failed to open EtherTalk helper."))
                }
            }
        }
    }

    func send(frame: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AppleTalkDiscoveryError.notAvailable(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AppleTalkDiscoveryError.notAvailable("EtherTalk helper not available."))
                return
            }
            proxy.send(frame: frame) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AppleTalkDiscoveryError.notAvailable(errorMessage ?? "Failed to send EtherTalk frame."))
                }
            }
        }
    }

    func readOnce() async throws -> Data? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data?, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AppleTalkDiscoveryError.notAvailable(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AppleTalkDiscoveryError.notAvailable("EtherTalk helper not available."))
                return
            }
            proxy.readOnce { data, errorMessage in
                if let errorMessage {
                    result.fail(AppleTalkDiscoveryError.notAvailable(errorMessage))
                } else {
                    result.succeed(data)
                }
            }
        }
    }

    func sendFrame(_ frame: Data) async throws {
        try await send(frame: frame)
    }

    func readFrame() async throws -> Data? {
        try await readOnce()
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AppleTalkDiscoveryError.notAvailable(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AppleTalkDiscoveryError.notAvailable("EtherTalk helper not available."))
                return
            }
            proxy.setLocalAddress(network: network, node: node) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AppleTalkDiscoveryError.notAvailable(errorMessage ?? "Failed to set AppleTalk address."))
                }
            }
        }
    }

    func sendDDP(
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AppleTalkDiscoveryError.notAvailable(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AppleTalkDiscoveryError.notAvailable("EtherTalk helper not available."))
                return
            }
            proxy.sendDDP(
                destinationNet: destinationNet,
                destinationNode: destinationNode,
                destinationSocket: destinationSocket,
                sourceSocket: sourceSocket,
                protocolType: protocolType,
                payload: payload
            ) { success, errorMessage in
                if success {
                    result.succeed(())
                } else {
                    result.fail(AppleTalkDiscoveryError.notAvailable(errorMessage ?? "Failed to send DDP datagram."))
                }
            }
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<AppleTalkDatagram?, Error>) in
            let result = XPCContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                result.fail(AppleTalkDiscoveryError.notAvailable(error.localizedDescription))
            } as? EtherTalkHelperProtocol
            guard let proxy else {
                result.fail(AppleTalkDiscoveryError.notAvailable("EtherTalk helper not available."))
                return
            }
            proxy.readDDP { datagram, errorMessage in
                if let errorMessage {
                    result.fail(AppleTalkDiscoveryError.notAvailable(errorMessage))
                } else {
                    result.succeed(datagram)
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
        try await sendDDP(
            destinationNet: destination.network,
            destinationNode: destination.node,
            destinationSocket: destination.socket,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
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
func createCLIXPCHelperClient() throws -> AppleTalkDatagramIO {
    return try EtherTalkHelperClient()
}
#else
import Foundation
import AppleTalkCore

/// Create an EtherTalkHelperClient for XPC-based access.
/// Not available on Linux - throws an error.
func createCLIXPCHelperClient() throws -> AppleTalkDatagramIO {
    throw AppleTalkDiscoveryError.notAvailable("XPC helper is not available on Linux. Use --mode local with root privileges.")
}
#endif

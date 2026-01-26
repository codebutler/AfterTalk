// XPCTransport.swift
// AFPProtocol
//
// AFPTransport implementation that forwards all calls via XPC to ClassicShareHelper
// Used by both FSKit extension and CLI for AFP connections

#if os(macOS)
import Foundation
import Shared
import Logging

private let logger = Logger(label: "com.classicshare.xpctransport")

/// Parse an error message for AFP error codes
private func parseAFPErrorFromString(_ message: String) -> AFPError? {
    let pattern = "AFP error (-?\\d+)"
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
          let codeRange = Range(match.range(at: 1), in: message),
          let code = Int32(message[codeRange]) else {
        return nil
    }
    return AFPError(code: code)
}

/// Error types for XPC transport operations
public enum XPCTransportError: LocalizedError {
    case serviceUnavailable
    case connectionFailed(String)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .serviceUnavailable:
            return "ClassicShareHelper XPC service unavailable"
        case .connectionFailed(let message):
            return "Connection failed: \(message)"
        case .commandFailed(let message):
            return "Command failed: \(message)"
        }
    }
}

/// AFPTransport implementation that forwards to ClassicShareHelper via XPC
public actor XPCTransport: AFPTransport {
    // Using nonisolated(unsafe) because NSXPCConnection is thread-safe
    private nonisolated(unsafe) var _connection: NSXPCConnection?
    private var proxy: ClassicShareTransportProtocol?

    private let xpcTransport: XPCNetworkTransport
    private let serverNet: UInt16
    private let serverNode: UInt8
    private let serverSocket: UInt8
    private let clientHandler: ClassicShareTransportClientProtocol?
    private let onInvalidation: (@Sendable () -> Void)?

    /// Initialize with XPCNetworkTransport
    public init(
        xpcTransport: XPCNetworkTransport,
        serverNet: UInt16,
        serverNode: UInt8,
        serverSocket: UInt8,
        clientHandler: ClassicShareTransportClientProtocol? = nil,
        onInvalidation: (@Sendable () -> Void)? = nil
    ) {
        self.xpcTransport = xpcTransport
        self.serverNet = serverNet
        self.serverNode = serverNode
        self.serverSocket = serverSocket
        self.clientHandler = clientHandler
        self.onInvalidation = onInvalidation
    }

    // MARK: - AFPTransport Protocol

    public func connect() async throws {
        logger.info("XPCTransport: connect() for \(xpcTransport.description)")

        let activeProxy: ClassicShareTransportProtocol
        if let existingProxy = proxy {
            activeProxy = existingProxy
        } else {
            let conn = NSXPCConnection(machServiceName: ClassicShareHelperServiceName, options: .privileged)
            let transportInterface = NSXPCInterface(with: ClassicShareTransportProtocol.self)

            // Register XPCNetworkTransport for the unified connect method
            transportInterface.setClasses(
                NSSet(array: [XPCNetworkTransport.self]) as! Set<AnyHashable>,
                for: #selector(ClassicShareTransportProtocol.connect(transport:serverNet:serverNode:serverSocket:reply:)),
                argumentIndex: 0,
                ofReply: false
            )

            conn.remoteObjectInterface = transportInterface

            if let handler = clientHandler {
                conn.exportedInterface = NSXPCInterface(with: ClassicShareTransportClientProtocol.self)
                conn.exportedObject = handler
            }

            let invalidationCallback = onInvalidation
            conn.invalidationHandler = { [weak self] in
                logger.info("XPCTransport: Connection invalidated")
                invalidationCallback?()
                Task { [weak self] in await self?.handleConnectionInvalidated() }
            }

            conn.resume()
            self._connection = conn

            guard let remoteProxy = conn.remoteObjectProxy as? ClassicShareTransportProtocol else {
                throw XPCTransportError.serviceUnavailable
            }
            self.proxy = remoteProxy
            activeProxy = remoteProxy
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            activeProxy.connect(transport: xpcTransport, serverNet: serverNet, serverNode: serverNode, serverSocket: serverSocket) { success, error in
                if success { cont.resume() }
                else { cont.resume(throwing: XPCTransportError.connectionFailed(error ?? "Unknown")) }
            }
        }
    }

    public func disconnect() async {
        guard let proxy = proxy else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            proxy.disconnect { cont.resume() }
        }
    }

    public func close() async {
        await disconnect()
        _connection?.invalidate()
        _connection = nil
        proxy = nil
    }

    public func setConnectionInfo(username: String) async {
        guard let proxy = proxy else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            proxy.setConnectionInfo(username: username) { cont.resume() }
        }
    }

    public func getServerStatus() async throws -> Data {
        let proxy = try requireProxy()
        return try await withCheckedThrowingContinuation { cont in
            proxy.getServerStatus { data, error in
                if let data = data { cont.resume(returning: data) }
                else { cont.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown")) }
            }
        }
    }

    public func openSession() async throws {
        let proxy = try requireProxy()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            proxy.openSession { success, error in
                if success { cont.resume() }
                else { cont.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown")) }
            }
        }
    }

    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        let proxy = try requireProxy()
        return try await withCheckedThrowingContinuation { cont in
            proxy.sendAFPCommand(commandData) { data, error in
                if let data = data {
                    cont.resume(returning: data)
                } else if let errorMsg = error, let afpError = parseAFPErrorFromString(errorMsg) {
                    cont.resume(throwing: afpError)
                } else {
                    cont.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown"))
                }
            }
        }
    }

    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        let proxy = try requireProxy()
        return try await withCheckedThrowingContinuation { cont in
            proxy.sendAFPWrite(commandData, writeData: writeData) { data, error in
                if let data = data {
                    cont.resume(returning: data)
                } else if let errorMsg = error, let afpError = parseAFPErrorFromString(errorMsg) {
                    cont.resume(throwing: afpError)
                } else {
                    cont.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown"))
                }
            }
        }
    }

    public nonisolated var xpcConnection: NSXPCConnection? { _connection }

    /// Get the proxy or throw if not connected
    private func requireProxy() throws -> ClassicShareTransportProtocol {
        guard let proxy = proxy else { throw XPCTransportError.serviceUnavailable }
        return proxy
    }

    private func handleConnectionInvalidated() {
        _connection = nil
        proxy = nil
    }
}

/// Handles callbacks from ClassicShareHelper
public final class XPCClientHandler: NSObject, ClassicShareTransportClientProtocol {
    public override init() { super.init() }
    public func connectionDidClose(error: String?) {}
    public func didReceiveData(_ data: Data) {}
}
#endif

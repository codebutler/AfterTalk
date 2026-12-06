// XPCTransport.swift
// AFPProtocol
//
// AFPTransport implementation that forwards all calls via XPC to AfterTalkHelper
// Used by both FSKit extension and CLI for AFP connections

#if os(macOS)
import Foundation
import Shared
import Logging
import NIOConcurrencyHelpers

private let logger = Logger(label: "com.codebutler.aftertalk.xpctransport")

/// Error types for XPC transport operations
public enum XPCTransportError: LocalizedError, Sendable {
    case serviceUnavailable
    case connectionFailed(String)
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .serviceUnavailable:
            return "AfterTalkHelper XPC service unavailable"
        case .connectionFailed(let message):
            return "Connection failed: \(message)"
        case .commandFailed(let message):
            return "Command failed: \(message)"
        }
    }
}

/// Thread-safe one-shot continuation guard so XPC reply + errorHandler + invalidation never double-resume or hang.
private final class OneShotContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NIOLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont = lock.withLock { () -> CheckedContinuation<T, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(throwing: error)
    }
}

/// Lock-protected connection and pending-request state accessible from nonisolated XPC callbacks and `deinit`.
private final class XPCTransportState: @unchecked Sendable {
    private let lock = NIOLock()
    private var connection: NSXPCConnection?
    private var pendingFails: [UUID: @Sendable (Error) -> Void] = [:]

    func getConnection() -> NSXPCConnection? {
        lock.withLock { connection }
    }

    func setConnection(_ newConnection: NSXPCConnection?) {
        lock.withLock { connection = newConnection }
    }

    func takeConnection() -> NSXPCConnection? {
        lock.withLock {
            let current = connection
            connection = nil
            return current
        }
    }

    func clearConnectionIfMatching(_ target: NSXPCConnection) {
        lock.withLock {
            if connection === target {
                connection = nil
            }
        }
    }

    func registerPending(_ id: UUID, fail: @escaping @Sendable (Error) -> Void) {
        lock.withLock {
            pendingFails[id] = fail
        }
    }

    func unregisterPending(_ id: UUID) {
        lock.withLock {
            _ = pendingFails.removeValue(forKey: id)
        }
    }

    func failPending(_ id: UUID, with error: Error) {
        let fail = lock.withLock { pendingFails.removeValue(forKey: id) }
        fail?(error)
    }

    func failAllPending(with error: Error) {
        let fails = lock.withLock { () -> [@Sendable (Error) -> Void] in
            let all = Array(pendingFails.values)
            pendingFails.removeAll()
            return all
        }
        for fail in fails {
            fail(error)
        }
    }
}

/// AFPTransport implementation that forwards to AfterTalkHelper via XPC
public actor XPCTransport: AFPTransport {
    private let state = XPCTransportState()

    private let xpcTransport: XPCNetworkTransport
    private let serverNet: UInt16
    private let serverNode: UInt8
    private let serverSocket: UInt8
    private let clientHandler: AfterTalkTransportClientProtocol?
    private let onInvalidation: (@Sendable () -> Void)?

    /// Initialize with XPCNetworkTransport
    public init(
        xpcTransport: XPCNetworkTransport,
        serverNet: UInt16,
        serverNode: UInt8,
        serverSocket: UInt8,
        clientHandler: AfterTalkTransportClientProtocol? = nil,
        onInvalidation: (@Sendable () -> Void)? = nil
    ) {
        self.xpcTransport = xpcTransport
        self.serverNet = serverNet
        self.serverNode = serverNode
        self.serverSocket = serverSocket
        self.clientHandler = clientHandler
        self.onInvalidation = onInvalidation
    }

    deinit {
        let conn = state.takeConnection()
        conn?.invalidate()
        state.failAllPending(with: XPCTransportError.serviceUnavailable)
    }

    // MARK: - AFPTransport Protocol

    public func connect() async throws {
        logger.info("XPCTransport: connect() for \(xpcTransport.description)")

        let conn: NSXPCConnection
        if let existing = state.getConnection() {
            conn = existing
        } else {
            let newConn = NSXPCConnection(machServiceName: AfterTalkHelperServiceName, options: .privileged)
            let transportInterface = NSXPCInterface(with: AfterTalkTransportProtocol.self)

            // Register XPCNetworkTransport for the unified connect method
            transportInterface.setClasses(
                NSSet(array: [XPCNetworkTransport.self]) as! Set<AnyHashable>,
                for: #selector(AfterTalkTransportProtocol.connect(transport:serverNet:serverNode:serverSocket:reply:)),
                argumentIndex: 0,
                ofReply: false
            )

            newConn.remoteObjectInterface = transportInterface

            if let handler = clientHandler {
                newConn.exportedInterface = NSXPCInterface(with: AfterTalkTransportClientProtocol.self)
                newConn.exportedObject = handler
            }

            let stateBox = self.state
            let invalidationCallback = onInvalidation
            newConn.interruptionHandler = {
                logger.warning("XPCTransport: Connection interrupted")
                stateBox.failAllPending(with: XPCTransportError.serviceUnavailable)
            }
            newConn.invalidationHandler = { [weak newConn] in
                logger.info("XPCTransport: Connection invalidated")
                if let newConn {
                    stateBox.clearConnectionIfMatching(newConn)
                }
                stateBox.failAllPending(with: XPCTransportError.serviceUnavailable)
                invalidationCallback?()
            }

            state.setConnection(newConn)
            newConn.resume()
            conn = newConn
        }

        try await invokeXPC(on: conn) { proxy, done in
            proxy.connect(
                transport: self.xpcTransport,
                serverNet: self.serverNet,
                serverNode: self.serverNode,
                serverSocket: self.serverSocket
            ) { success, error in
                if success {
                    done(.success(()))
                } else {
                    done(.failure(XPCTransportError.connectionFailed(error ?? "Unknown")))
                }
            }
        }
    }

    public func disconnect() async {
        guard let conn = state.getConnection() else { return }
        _ = try? await invokeXPC(on: conn) { proxy, done in
            proxy.disconnect {
                done(.success(()))
            }
        }
    }

    public func close() async {
        await disconnect()
        let conn = state.takeConnection()
        conn?.invalidate()
        state.failAllPending(with: XPCTransportError.serviceUnavailable)
    }

    public func setConnectionInfo(username: String) async {
        guard let conn = state.getConnection() else { return }
        _ = try? await invokeXPC(on: conn) { proxy, done in
            proxy.setConnectionInfo(username: username) {
                done(.success(()))
            }
        }
    }

    public func getServerStatus() async throws -> Data {
        let conn = try requireConnection()
        return try await invokeXPC(on: conn) { proxy, done in
            proxy.getServerStatus { data, error in
                if let data {
                    done(.success(data))
                } else {
                    done(.failure(XPCTransportError.commandFailed(error ?? "Unknown")))
                }
            }
        }
    }

    public func openSession() async throws {
        let conn = try requireConnection()
        try await invokeXPC(on: conn) { proxy, done in
            proxy.openSession { success, error in
                if success {
                    done(.success(()))
                } else {
                    done(.failure(XPCTransportError.commandFailed(error ?? "Unknown")))
                }
            }
        }
    }

    public func sendAFPCommand(_ commandData: Data) async throws -> Data {
        let conn = try requireConnection()
        return try await invokeXPC(on: conn) { proxy, done in
            proxy.sendAFPCommand(commandData) { data, afpErrorCode, error in
                if afpErrorCode != 0 {
                    // Preserves structured AFP error code AND payload (e.g. -5001 Randnum challenge, -5009 FPRead EOF data)
                    done(.failure(AFPError(code: afpErrorCode, payload: data ?? Data())))
                } else if let data {
                    done(.success(data))
                } else {
                    done(.failure(XPCTransportError.commandFailed(error ?? "Unknown")))
                }
            }
        }
    }

    public func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        let conn = try requireConnection()
        return try await invokeXPC(on: conn) { proxy, done in
            proxy.sendAFPWrite(commandData, writeData: writeData) { data, afpErrorCode, error in
                if afpErrorCode != 0 {
                    done(.failure(AFPError(code: afpErrorCode, payload: data ?? Data())))
                } else if let data {
                    done(.success(data))
                } else {
                    done(.failure(XPCTransportError.commandFailed(error ?? "Unknown")))
                }
            }
        }
    }

    public nonisolated var xpcConnection: NSXPCConnection? {
        state.getConnection()
    }

    // MARK: - Private XPC Helpers

    private func requireConnection() throws -> NSXPCConnection {
        guard let conn = state.getConnection() else {
            throw XPCTransportError.serviceUnavailable
        }
        return conn
    }

    private func invokeXPC<T: Sendable>(
        on conn: NSXPCConnection,
        call: @escaping @Sendable (AfterTalkTransportProtocol, @escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        let requestID = UUID()
        let stateBox = self.state
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let oneShot = OneShotContinuation(continuation)

                let finish: @Sendable (Result<T, Error>) -> Void = { result in
                    stateBox.unregisterPending(requestID)
                    switch result {
                    case .success(let value):
                        oneShot.resume(returning: value)
                    case .failure(let error):
                        oneShot.resume(throwing: error)
                    }
                }

                stateBox.registerPending(requestID) { error in
                    oneShot.resume(throwing: error)
                }

                let proxyObj = conn.remoteObjectProxyWithErrorHandler { error in
                    finish(.failure(XPCTransportError.commandFailed(error.localizedDescription)))
                }

                guard let proxy = proxyObj as? AfterTalkTransportProtocol else {
                    finish(.failure(XPCTransportError.serviceUnavailable))
                    return
                }

                call(proxy, finish)
            }
        } onCancel: {
            stateBox.failPending(requestID, with: CancellationError())
        }
    }
}

/// Handles callbacks from AfterTalkHelper
public final class XPCClientHandler: NSObject, AfterTalkTransportClientProtocol {
    public override init() { super.init() }
    public func connectionDidClose(error: String?) {}
    public func didReceiveData(_ data: Data) {}
}
#endif

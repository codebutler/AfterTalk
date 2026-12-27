// XPCConnection.swift
// Shared
//
// Async/await wrapper for NSXPCConnection.
// Provides type-safe proxy access with automatic error handling
// and continuation management. No third-party dependencies.

#if os(macOS)
public import Foundation

/// Errors from the XPC connection wrapper
public enum XPCError: Error, LocalizedError {
    /// The XPC connection was invalidated (process crashed or was killed)
    case connectionInvalidated

    /// The XPC connection was interrupted (transient error, may reconnect)
    case connectionInterrupted

    /// The XPC call returned nil unexpectedly
    case unexpectedNil

    /// The XPC service is unavailable
    case serviceUnavailable

    public var errorDescription: String? {
        switch self {
        case .connectionInvalidated:
            return "XPC connection invalidated"
        case .connectionInterrupted:
            return "XPC connection interrupted"
        case .unexpectedNil:
            return "XPC call returned nil unexpectedly"
        case .serviceUnavailable:
            return "XPC service unavailable"
        }
    }
}

/// Type-safe async/await wrapper for NSXPCConnection
///
/// Usage:
/// ```swift
/// let conn = XPCConnection<AfterTalkDSIProtocol>(
///     serviceName: AfterTalkHelperServiceName,
///     interface: AfterTalkDSIXPC.interface()
/// )
///
/// // Void call
/// try await conn.callVoid { proxy, reply in
///     proxy.connect(host: "192.168.1.50", port: 548, reply: reply)
/// }
///
/// // Call with return value
/// let data: Data = try await conn.call { proxy, reply in
///     proxy.recv(reply: reply)
/// }
/// ```
public final class XPCConnection<Protocol>: @unchecked Sendable {
    private let connection: NSXPCConnection
    private let lock = NSLock()
    private var isInvalidated = false

    /// Initialize with a Mach service name (for launchd daemons)
    public init(serviceName: String, interface: NSXPCInterface) {
        connection = NSXPCConnection(machServiceName: serviceName, options: .privileged)
        connection.remoteObjectInterface = interface
        connection.invalidationHandler = { [weak self] in
            self?.lock.withLock { self?.isInvalidated = true }
        }
        connection.resume()
    }

    deinit {
        connection.invalidate()
    }

    /// The underlying NSXPCConnection (for configuring exported interfaces, etc.)
    public var rawConnection: NSXPCConnection { connection }

    /// Invalidate the connection
    public func invalidate() {
        connection.invalidate()
    }

    /// Call an XPC method that returns a result via (T?, (any Error)?) -> Void callback
    public func call<T: Sendable>(_ block: @escaping @Sendable (Protocol, @escaping @Sendable (T?, (any Error)?) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let proxy = self.connection.remoteObjectProxyWithErrorHandler { error in
                continuation.resume(throwing: error)
            }

            guard let typedProxy = proxy as? Protocol else {
                continuation.resume(throwing: XPCError.serviceUnavailable)
                return
            }

            block(typedProxy) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let result {
                    continuation.resume(returning: result)
                } else {
                    continuation.resume(throwing: XPCError.unexpectedNil)
                }
            }
        }
    }

    /// Call an XPC method that returns only an error via ((any Error)?) -> Void callback
    public func callVoid(_ block: @escaping @Sendable (Protocol, @escaping @Sendable ((any Error)?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let proxy = self.connection.remoteObjectProxyWithErrorHandler { error in
                continuation.resume(throwing: error)
            }

            guard let typedProxy = proxy as? Protocol else {
                continuation.resume(throwing: XPCError.serviceUnavailable)
                return
            }

            block(typedProxy) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}
#endif

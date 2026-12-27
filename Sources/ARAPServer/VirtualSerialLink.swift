// VirtualSerialLink.swift
// ARAPServer
//
// Pure-Swift, WASI-safe paired in-memory `SerialByteStream` endpoints for
// deterministic unit and end-to-end ARAP server/client testing without
// physical serial adapters or OS sockets.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore

/// Lightweight WASI-safe mutual exclusion lock for `VirtualSerialEndpoint`.
private final class VirtualSerialLock: @unchecked Sendable {
    #if !os(WASI)
    private let lock = NSLock()
    #endif

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        #if os(WASI)
        return try body()
        #else
        lock.lock()
        defer { lock.unlock() }
        return try body()
        #endif
    }
}

/// In-memory asynchronous serial byte stream endpoint wired to a peer endpoint.
///
/// Writing bytes to endpoint A yields them on endpoint B's `incomingBytes()` stream
/// (and vice versa). Optionally supports chunked/byte-by-byte fragmentation to test
/// MNP4 framing and AT command parsing under realistic UART delivery boundaries.
public final class VirtualSerialEndpoint: SerialByteStream, @unchecked Sendable {
    public let deviceDescription: String

    private let lock = VirtualSerialLock()
    private weak var peer: VirtualSerialEndpoint?
    private let maxWriteChunkSize: Int?
    private var isOpen = false
    private var isClosed = false
    private let incoming: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    private init(description: String, maxWriteChunkSize: Int? = nil) {
        self.deviceDescription = description
        self.maxWriteChunkSize = maxWriteChunkSize
        var cont: AsyncStream<Data>.Continuation!
        self.incoming = AsyncStream<Data>(bufferingPolicy: .unbounded) { c in
            cont = c
        }
        self.continuation = cont
    }

    /// Create a connected pair `(serverEnd, clientEnd)` of virtual serial byte streams.
    ///
    /// - Parameter maxWriteChunkSize: Optional maximum chunk size delivered per yield
    ///   (e.g., `1` for 1-byte-at-a-time stress testing of `MNP4AsyncFramer` & `ATModemResponder`).
    public static func makePair(
        label: String = "virtual-arap",
        maxWriteChunkSize: Int? = nil
    ) -> (server: VirtualSerialEndpoint, client: VirtualSerialEndpoint) {
        let server = VirtualSerialEndpoint(description: "virtual://\(label)/server", maxWriteChunkSize: maxWriteChunkSize)
        let client = VirtualSerialEndpoint(description: "virtual://\(label)/client", maxWriteChunkSize: maxWriteChunkSize)
        server.peer = client
        client.peer = server
        return (server, client)
    }

    public func open() async throws {
        lock.withLock {
            isOpen = true
        }
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let target: VirtualSerialEndpoint? = lock.withLock {
            guard isOpen, !isClosed else { return nil }
            return peer
        }
        guard let target else {
            throw SerialPortError.notOpen
        }
        if let maxChunk = maxWriteChunkSize, maxChunk > 0, data.count > maxChunk {
            var idx = data.startIndex
            while idx < data.endIndex {
                let end = data.index(idx, offsetBy: min(maxChunk, data.distance(from: idx, to: data.endIndex)))
                target.deliver(Data(data[idx..<end]))
                idx = end
            }
        } else {
            target.deliver(data)
        }
    }

    public func incomingBytes() async -> AsyncStream<Data> {
        incoming
    }

    public func close() async {
        let peerToNotify: VirtualSerialEndpoint? = lock.withLock {
            guard !isClosed else { return nil }
            isClosed = true
            isOpen = false
            return peer
        }
        continuation.finish()
        peerToNotify?.finishIncoming()
    }

    private func deliver(_ data: Data) {
        let canDeliver = lock.withLock { !isClosed }
        guard canDeliver else { return }
        continuation.yield(data)
    }

    private func finishIncoming() {
        continuation.finish()
    }
}

// WASIVNetBridge.swift
// AfterTalkGUI
//
// JS <-> WASI virtual TCP/IP socket, MacIP raw-IPv4, browser HTTP fetch, and
// browser P2P peering bridge connecting `AfterTalkGUI.wasm` to the pure-JS
// `VirtualTCPIPRouter` (`scripts/wasm/demo/vnet/router.mjs`) and
// `BrowserP2PBridge` (`scripts/wasm/demo/p2p-bridge.mjs`).

#if os(WASI)

import Foundation
import AppleTalkCore
import AppleTalkP2P
import AppleTalkRouter
import HostPolledExecutor
import Utilities

// MARK: - Host Imports ("aftertalk_gui")

/// Opens a virtual TCP listener on `10.0.2.1:<port>` inside `VirtualTCPIPRouter`.
/// Returns a positive `listenerId`, or `-1` if the port is invalid or already bound.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_tcp_listen")
func aftertalk_vnet_tcp_listen(_ port: Int32) -> Int32

/// Closes a previously opened virtual TCP listener.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_tcp_unlisten")
func aftertalk_vnet_tcp_unlisten(_ listenerId: Int32)

/// Opens an outbound virtual TCP connection from `10.0.2.1` to `host:port`.
/// Returns a positive `connId`, or `-1` on invalid/unresolvable target.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_tcp_connect")
func aftertalk_vnet_tcp_connect(
    _ hostPtr: UnsafeRawPointer?,
    _ hostLen: Int32,
    _ port: Int32
) -> Int32

/// Writes bytes into an active virtual TCP connection (`connId`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_tcp_send")
func aftertalk_vnet_tcp_send(
    _ connId: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) -> Int32

/// Gracefully closes an active virtual TCP connection (`connId`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_tcp_close")
func aftertalk_vnet_tcp_close(_ connId: Int32)

/// Opens a virtual UDP socket bound to `10.0.2.1:<port>` (`0` = ephemeral) and
/// joins comma-separated IPv4 multicast groups (`mcastPtr`/`mcastLen`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_udp_open")
func aftertalk_vnet_udp_open(
    _ port: Int32,
    _ mcastPtr: UnsafeRawPointer?,
    _ mcastLen: Int32
) -> Int32

/// Sends one virtual UDP datagram from `sockId` to `host:port`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_udp_send")
func aftertalk_vnet_udp_send(
    _ sockId: Int32,
    _ hostPtr: UnsafeRawPointer?,
    _ hostLen: Int32,
    _ port: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) -> Int32

/// Closes a virtual UDP socket (`sockId`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_udp_close")
func aftertalk_vnet_udp_close(_ sockId: Int32)

/// Registers a MacIP-leased IPv4 address with `VirtualTCPIPRouter` so it proxy-ARPs
/// for that host and delivers return IPv4 packets via `aftertalk_vnet_on_macip_rx`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_macip_register")
func aftertalk_vnet_macip_register(_ ipPtr: UnsafeRawPointer?, _ ipLen: Int32) -> Int32

/// Unregisters a MacIP-leased IPv4 address from `VirtualTCPIPRouter`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_macip_unregister")
func aftertalk_vnet_macip_unregister(_ ipPtr: UnsafeRawPointer?, _ ipLen: Int32)

/// Injects one raw IPv4 packet received from a Classic Mac over DDP type 22
/// into `VirtualTCPIPRouter`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_macip_tx")
func aftertalk_vnet_macip_tx(_ pktPtr: UnsafeRawPointer?, _ pktLen: Int32) -> Int32

/// Initiates an asynchronous browser `fetch()` for the Retro HTTP Proxy upstream. The content type
/// and the body are those of the request, and empty for one without a body.
/// Completion is delivered via `aftertalk_vnet_on_http_fetch_done`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_vnet_http_fetch")
func aftertalk_vnet_http_fetch(
    _ reqId: Int32,
    _ methodPtr: UnsafeRawPointer?,
    _ methodLen: Int32,
    _ urlPtr: UnsafeRawPointer?,
    _ urlLen: Int32,
    _ contentTypePtr: UnsafeRawPointer?,
    _ contentTypeLen: Int32,
    _ bodyPtr: UnsafeRawPointer?,
    _ bodyLen: Int32
) -> Int32

/// Starts `BrowserP2PBridge` (Nostr relay pool + WebRTC DataChannel + optional BroadcastChannel)
/// with JSON-encoded configuration (`displayName`, `zoneName`, `note`, `visibility`, `services`,
/// `relays`, `trustedPeers`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_p2p_start")
func aftertalk_p2p_start(_ cfgJsonPtr: UnsafeRawPointer?, _ cfgJsonLen: Int32)

/// Updates live P2P configuration (`displayName`, `zoneName`, `note`, `visibility`, `services`, `relays`).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_p2p_update_config")
func aftertalk_p2p_update_config(_ cfgJsonPtr: UnsafeRawPointer?, _ cfgJsonLen: Int32)

/// Stops `BrowserP2PBridge` and detaches all remote peer ports.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_p2p_stop")
func aftertalk_p2p_stop()

/// Sends a structured JSON P2P action (`send_trust_request`, `connect_public_guest`,
/// `approve_request`, `revoke_peer`, `connect_trusted`, `accept_public_guest`) to JS.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_p2p_action")
func aftertalk_p2p_action(_ actionJsonPtr: UnsafeRawPointer?, _ actionJsonLen: Int32)

/// Passes a pasted WebRTC SDP offer/answer code (`aftertalk-offer:` / `aftertalk-answer:`)
/// to `BrowserP2PBridge`.
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_p2p_accept_signal")
func aftertalk_p2p_accept_signal(_ codePtr: UnsafeRawPointer?, _ codeLen: Int32)

/// Sends one raw Long-Header AppleTalk DDP datagram (`13...599` bytes) from WASI
/// `P2PRouterPort` / `P2PAppleTalkService` out over `peerID`'s browser WebRTC `"ddp"`
/// DataChannel or same-browser `BroadcastChannel` tunnel (`docs/P2P_PROTOCOL.md` §4.3, §6.1).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_p2p_send_ddp")
func aftertalk_p2p_send_ddp(
    _ peerIdPtr: UnsafeRawPointer?,
    _ peerIdLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
)

/// Sends one UTF-8 JSON `P2PControlMessage` payload from WASI `P2PRouterPort` / `P2PManager`
/// out over `peerID`'s reliable browser WebRTC `"ctrl"` DataChannel or same-browser
/// `BroadcastChannel` control stream (`docs/P2P_PROTOCOL.md` §5).
@_extern(wasm, module: "aftertalk_gui", name: "aftertalk_p2p_send_ctrl")
func aftertalk_p2p_send_ctrl(
    _ peerIdPtr: UnsafeRawPointer?,
    _ peerIdLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
)

// MARK: - Swift Async Virtual TCP/UDP/MacIP/HTTP/P2P Wrappers

/// Errors surfaced by the browser virtual TCP/IP socket bridge.
enum WASIVNetError: Error, LocalizedError, Sendable {
    case bindFailed(UInt16)
    case connectFailed(String, UInt16)
    case connectionClosed
    case timeout
    case httpFetchFailed(String)

    var errorDescription: String? {
        switch self {
        case .bindFailed(let port):
            return "Could not bind virtual port \(port) on 10.0.2.1."
        case .connectFailed(let host, let port):
            return "Could not connect to \(host):\(port) over the virtual TCP/IP network."
        case .connectionClosed:
            return "Virtual TCP connection closed."
        case .timeout:
            return "Virtual network operation timed out."
        case .httpFetchFailed(let msg):
            return msg
        }
    }
}

/// One bidirectional virtual TCP stream backed by `VirtualTCPIPRouter` (`10.0.2.1`).
final class WASIVNetTCPConnection: @unchecked Sendable {
    let id: Int32
    let remoteHost: String
    let remotePort: UInt16

    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private var iterator: AsyncStream<Data>.AsyncIterator?
    private var connectWaiter: CheckedContinuation<Bool, Never>?
    private var connectResult: Bool?
    private var isClosed = false
    /// Whether the other side will send no more. This side may still send (RFC 9293, 3.6,
    /// CLOSE-WAIT): old browsers close their half after a request and then wait for the answer.
    private var remoteFinished = false
    /// Whether the connection was reset, instead of closed by the other side.
    private(set) var endedInError = false

    init(id: Int32, remoteHost: String, remotePort: UInt16, alreadyConnected: Bool) {
        self.id = id
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        var cont: AsyncStream<Data>.Continuation!
        self.stream = AsyncStream<Data> { cont = $0 }
        self.continuation = cont
        if alreadyConnected {
            self.connectResult = true
        }
    }

    /// Opens an outbound virtual TCP connection from `10.0.2.1` to `host:port`.
    static func connect(host: String, port: UInt16, timeout: Duration = .seconds(5)) async throws -> WASIVNetTCPConnection {
        try WASINetworkAddressGuard.validate(host)
        let hostBytes = Array(host.utf8)
        let connId: Int32 = hostBytes.withUnsafeBytes { buf in
            aftertalk_vnet_tcp_connect(buf.baseAddress, Int32(buf.count), Int32(port))
        }
        guard connId > 0 else {
            throw WASIVNetError.connectFailed(host, port)
        }
        let conn = WASIVNetTCPConnection(id: connId, remoteHost: host, remotePort: port, alreadyConnected: false)
        WASIVNetRegistry.shared.registerConnection(conn)

        let ok = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await conn.waitForConnect()
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            // The group waits for `waitForConnect()`, which only ends when the connection does.
            if !first { conn.close() }
            group.cancelAll()
            return first
        }

        if !ok {
            conn.close()
            throw WASIVNetError.connectFailed(host, port)
        }
        return conn
    }

    private func waitForConnect() async -> Bool {
        if let result = connectResult { return result }
        return await withCheckedContinuation { cont in
            if let result = connectResult {
                cont.resume(returning: result)
            } else {
                connectWaiter = cont
            }
        }
    }

    func handleConnected(_ ok: Bool) {
        connectResult = ok
        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(returning: ok)
        }
        if !ok {
            handleRemoteClose(isError: true)
        }
    }

    func handleIncomingData(_ data: Data) {
        guard !isClosed, !remoteFinished, !data.isEmpty else { return }
        continuation.yield(data)
    }

    /// The other side closed its half, or with `isError` the whole connection is gone. After a normal
    /// close the connection stays registered until ``close()``, which also closes this side's half.
    func handleRemoteClose(isError: Bool) {
        guard !isClosed else { return }
        endedInError = isError
        if connectResult == nil {
            connectResult = false
            if let waiter = connectWaiter {
                connectWaiter = nil
                waiter.resume(returning: false)
            }
        }
        remoteFinished = true
        continuation.finish()
        guard isError else { return }
        isClosed = true
        WASIVNetRegistry.shared.unregisterConnection(id: id)
    }

    /// Reads the next chunk from the virtual TCP stream, or returns `nil` on EOF.
    func read() async -> Data? {
        if iterator == nil {
            iterator = stream.makeAsyncIterator()
        }
        return await iterator?.next()
    }

    /// Sends raw bytes over the virtual TCP stream.
    func write(_ data: Data) throws {
        guard !isClosed else { throw WASIVNetError.connectionClosed }
        guard !data.isEmpty else { return }
        let res: Int32 = data.withUnsafeBytes { buf in
            aftertalk_vnet_tcp_send(id, buf.baseAddress, Int32(buf.count))
        }
        if res < 0 {
            throw WASIVNetError.connectionClosed
        }
    }

    /// Gracefully closes the virtual TCP connection.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        if connectResult == nil { connectResult = false }
        if let waiter = connectWaiter {
            connectWaiter = nil
            waiter.resume(returning: false)
        }
        continuation.finish()
        WASIVNetRegistry.shared.unregisterConnection(id: id)
        aftertalk_vnet_tcp_close(id)
    }
}

/// Virtual TCP listener bound on `10.0.2.1:<port>` inside `VirtualTCPIPRouter`.
final class WASIVNetTCPListener: @unchecked Sendable {
    let id: Int32
    let port: UInt16
    let incoming: AsyncStream<WASIVNetTCPConnection>
    private let continuation: AsyncStream<WASIVNetTCPConnection>.Continuation
    private var isClosed = false

    private init(id: Int32, port: UInt16) {
        self.id = id
        self.port = port
        var cont: AsyncStream<WASIVNetTCPConnection>.Continuation!
        self.incoming = AsyncStream<WASIVNetTCPConnection> { cont = $0 }
        self.continuation = cont
    }

    static func listen(port: UInt16) throws -> WASIVNetTCPListener {
        let listenerId = aftertalk_vnet_tcp_listen(Int32(port))
        guard listenerId > 0 else {
            throw WASIVNetError.bindFailed(port)
        }
        let listener = WASIVNetTCPListener(id: listenerId, port: port)
        WASIVNetRegistry.shared.registerListener(listener)
        return listener
    }

    func handleAccept(_ conn: WASIVNetTCPConnection) {
        guard !isClosed else {
            conn.close()
            return
        }
        continuation.yield(conn)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        continuation.finish()
        WASIVNetRegistry.shared.unregisterListener(id: id)
        aftertalk_vnet_tcp_unlisten(id)
    }
}

/// One incoming UDP datagram delivered from `VirtualTCPIPRouter`.
struct WASIVNetUDPDatagram: Sendable {
    let sourceHost: String
    let sourcePort: UInt16
    let data: Data
}

/// Virtual UDP socket bound on `10.0.2.1:<port>` with optional IPv4 multicast memberships.
final class WASIVNetUDPSocket: @unchecked Sendable {
    let id: Int32
    let port: UInt16
    let incoming: AsyncStream<WASIVNetUDPDatagram>
    private let continuation: AsyncStream<WASIVNetUDPDatagram>.Continuation
    private var isClosed = false

    private init(id: Int32, port: UInt16) {
        self.id = id
        self.port = port
        var cont: AsyncStream<WASIVNetUDPDatagram>.Continuation!
        self.incoming = AsyncStream<WASIVNetUDPDatagram> { cont = $0 }
        self.continuation = cont
    }

    static func open(port: UInt16 = 0, multicastGroups: [String] = []) throws -> WASIVNetUDPSocket {
        let joined = multicastGroups.joined(separator: ",")
        let mcastBytes = Array(joined.utf8)
        let sockId: Int32 = mcastBytes.withUnsafeBytes { buf in
            aftertalk_vnet_udp_open(Int32(port), buf.baseAddress, Int32(buf.count))
        }
        guard sockId > 0 else {
            throw WASIVNetError.bindFailed(port)
        }
        let sock = WASIVNetUDPSocket(id: sockId, port: port)
        WASIVNetRegistry.shared.registerUDPSocket(sock)
        return sock
    }

    func handleDatagram(sourceHost: String, sourcePort: UInt16, data: Data) {
        guard !isClosed else { return }
        continuation.yield(WASIVNetUDPDatagram(sourceHost: sourceHost, sourcePort: sourcePort, data: data))
    }

    @discardableResult
    func send(to host: String, port: UInt16, data: Data) -> Bool {
        guard !isClosed else { return false }
        guard WASINetworkAddressGuard.rejectionMessage(for: host) == nil else { return false }
        let hostBytes = Array(host.utf8)
        return hostBytes.withUnsafeBytes { hBuf in
            data.withUnsafeBytes { dBuf in
                aftertalk_vnet_udp_send(
                    id,
                    hBuf.baseAddress,
                    Int32(hBuf.count),
                    Int32(port),
                    dBuf.baseAddress,
                    Int32(dBuf.count)
                ) >= 0
            }
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        continuation.finish()
        WASIVNetRegistry.shared.unregisterUDPSocket(id: id)
        aftertalk_vnet_udp_close(id)
    }
}

/// Result of a browser `fetch()` upstream HTTP request initiated by `WASIRetroHTTPProxy`.
struct WASIVNetHTTPResponse: Sendable {
    let status: Int
    let contentType: String
    let body: Data
    let error: String?
}

/// Async helper for performing browser `fetch()` upstream HTTP requests from WASI.
enum WASIVNetHTTPFetcher {
    static func fetch(
        method: String = "GET", url: String, requestContentType: String = "", requestBody: Data = Data(),
        timeout: Duration = .seconds(8)
    ) async -> WASIVNetHTTPResponse {
        let reqId = WASIVNetRegistry.shared.allocateHTTPRequestID()
        let response: WASIVNetHTTPResponse = await withTaskGroup(of: WASIVNetHTTPResponse?.self) { group in
            group.addTask {
                await withCheckedContinuation { cont in
                    WASIVNetRegistry.shared.registerHTTPWaiter(reqId: reqId, continuation: cont)
                    let mBytes = Array(method.utf8)
                    let uBytes = Array(url.utf8)
                    let tBytes = Array(requestContentType.utf8)
                    let started: Int32 = mBytes.withUnsafeBytes { mBuf in
                        uBytes.withUnsafeBytes { uBuf in
                            tBytes.withUnsafeBytes { tBuf in
                                requestBody.withUnsafeBytes { bBuf in
                                    aftertalk_vnet_http_fetch(
                                        reqId,
                                        mBuf.baseAddress,
                                        Int32(mBuf.count),
                                        uBuf.baseAddress,
                                        Int32(uBuf.count),
                                        tBuf.baseAddress,
                                        Int32(tBuf.count),
                                        bBuf.baseAddress,
                                        Int32(bBuf.count)
                                    )
                                }
                            }
                        }
                    }
                    if started < 0 {
                        WASIVNetRegistry.shared.resolveHTTPWaiter(
                            reqId: reqId,
                            response: WASIVNetHTTPResponse(
                                status: 502,
                                contentType: "text/plain",
                                body: Data(),
                                error: "Browser fetch bridge unavailable."
                            )
                        )
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            if let first = await group.next(), let resp = first {
                group.cancelAll()
                return resp
            }
            group.cancelAll()
            WASIVNetRegistry.shared.cancelHTTPWaiter(reqId: reqId)
            return WASIVNetHTTPResponse(
                status: 504,
                contentType: "text/plain",
                body: Data(),
                error: "Upstream fetch timed out."
            )
        }
        return response
    }
}

// MARK: - Central Single-Threaded WASI Dispatch Registry

/// Dispatches JS-to-WASI virtual network callbacks (`aftertalk_vnet_on_*` and
/// `aftertalk_p2p_on_state_json`) to their registered Swift objects.
final class WASIVNetRegistry: @unchecked Sendable {
    static let shared = WASIVNetRegistry()

    private var listeners: [Int32: WASIVNetTCPListener] = [:]
    private var connections: [Int32: WASIVNetTCPConnection] = [:]
    private var udpSockets: [Int32: WASIVNetUDPSocket] = [:]
    private var macipReceiveHandler: ((Data) -> Void)?
    private var httpWaiters: [Int32: CheckedContinuation<WASIVNetHTTPResponse, Never>] = [:]
    private var nextHTTPReqID: Int32 = 1

    private init() {}

    func registerListener(_ listener: WASIVNetTCPListener) {
        listeners[listener.id] = listener
    }

    func unregisterListener(id: Int32) {
        listeners.removeValue(forKey: id)
    }

    func registerConnection(_ conn: WASIVNetTCPConnection) {
        connections[conn.id] = conn
    }

    func unregisterConnection(id: Int32) {
        connections.removeValue(forKey: id)
    }

    func registerUDPSocket(_ sock: WASIVNetUDPSocket) {
        udpSockets[sock.id] = sock
    }

    func unregisterUDPSocket(id: Int32) {
        udpSockets.removeValue(forKey: id)
    }

    func setMacIPReceiveHandler(_ handler: ((Data) -> Void)?) {
        macipReceiveHandler = handler
    }

    func registerMacIPHost(_ ip: String) {
        let bytes = Array(ip.utf8)
        bytes.withUnsafeBytes { buf in
            _ = aftertalk_vnet_macip_register(buf.baseAddress, Int32(buf.count))
        }
    }

    func unregisterMacIPHost(_ ip: String) {
        let bytes = Array(ip.utf8)
        bytes.withUnsafeBytes { buf in
            aftertalk_vnet_macip_unregister(buf.baseAddress, Int32(buf.count))
        }
    }

    @discardableResult
    func sendMacIPPacket(_ rawIPv4: Data) -> Bool {
        rawIPv4.withUnsafeBytes { buf in
            aftertalk_vnet_macip_tx(buf.baseAddress, Int32(buf.count)) >= 0
        }
    }

    func allocateHTTPRequestID() -> Int32 {
        let id = nextHTTPReqID
        nextHTTPReqID = nextHTTPReqID == Int32.max ? 1 : nextHTTPReqID + 1
        return id
    }

    func registerHTTPWaiter(reqId: Int32, continuation: CheckedContinuation<WASIVNetHTTPResponse, Never>) {
        httpWaiters[reqId] = continuation
    }

    func resolveHTTPWaiter(reqId: Int32, response: WASIVNetHTTPResponse) {
        if let waiter = httpWaiters.removeValue(forKey: reqId) {
            waiter.resume(returning: response)
        }
    }

    func cancelHTTPWaiter(reqId: Int32) {
        if let waiter = httpWaiters.removeValue(forKey: reqId) {
            waiter.resume(returning: WASIVNetHTTPResponse(
                status: 504,
                contentType: "text/plain",
                body: Data(),
                error: "Upstream fetch timed out."
            ))
        }
    }

    // MARK: - Inbound Dispatch From JS Exports

    func onTCPAccept(listenerId: Int32, connId: Int32, remoteHost: String, remotePort: UInt16) {
        guard let listener = listeners[listenerId] else {
            aftertalk_vnet_tcp_close(connId)
            return
        }
        let conn = WASIVNetTCPConnection(
            id: connId,
            remoteHost: remoteHost,
            remotePort: remotePort,
            alreadyConnected: true
        )
        connections[connId] = conn
        listener.handleAccept(conn)
    }

    func onTCPConnected(connId: Int32, ok: Bool) {
        connections[connId]?.handleConnected(ok)
    }

    func onTCPData(connId: Int32, data: Data) {
        connections[connId]?.handleIncomingData(data)
    }

    func onTCPClose(connId: Int32, isError: Bool) {
        connections[connId]?.handleRemoteClose(isError: isError)
    }

    func onUDPData(sockId: Int32, srcHost: String, srcPort: UInt16, data: Data) {
        udpSockets[sockId]?.handleDatagram(sourceHost: srcHost, sourcePort: srcPort, data: data)
    }

    func onMacIPRx(_ rawIPv4: Data) {
        macipReceiveHandler?(rawIPv4)
    }
}

// MARK: - Browser P2P Bridge Installation

/// Connects to peers through the page's JavaScript.
///
/// Connects `AppleTalkP2P.P2PManager` on WASI directly to `scripts/wasm/demo/p2p-bridge.mjs`
/// (`NostrRelayPool` + standard browser `RTCPeerConnection` DataChannels + optional `BroadcastChannel`).
enum WASIP2PBridge {
    private struct IncomingIdentity: Decodable {
        let peerID: String
    }

    private struct IncomingP2PState: Decodable {
        struct Peer: Decodable {
            let peerId: String
            let displayName: String
            let zoneName: String?
            let transport: String?
            let relayed: Bool?
            let latencyMs: Int?
            let txFrames: Int?
            let rxFrames: Int?
        }
        struct DirPeer: Decodable {
            let peerID: String
            let displayName: String
            let zoneName: String?
            let note: String?
            let accessMode: String?
            let services: [String]?
            let protocolVersion: Int?
            let seenAtMs: Double?
        }
        struct RelayStatus: Decodable {
            let url: String
            let state: String
            let lastError: String?
            let lastConnectedAt: Double?
            let eventsReceived: Int?
            let eventsPublished: Int?
        }
        let broadcastChannelAvailable: Bool?
        let webrtcAvailable: Bool?
        // What strangers and peers sent is in here, so one bad entry must not cost the others.
        let peers: ReadableElements<Peer>?
        let directoryPeers: ReadableElements<DirPeer>?
        let relayStatuses: ReadableElements<RelayStatus>?
    }

    private struct IncomingInboxPayload: Decodable {
        let kind: String
        let fromPeerID: String
        let displayName: String?
        let zoneName: String?
        let note: String?
        let inviteToken: String?
        let viaDirectory: Bool?
        let protocolVersion: Int?
        let isFresh: Bool?
    }

    private static func encodeConfigJSON(
        displayName: String,
        zoneName: String,
        note: String,
        visibility: String,
        services: [String],
        relays: [String],
        trustedPeers: [(peerID: String, displayName: String)]? = nil
    ) -> [UInt8] {
        var obj: [String: Any] = [
            "displayName": displayName,
            "zoneName": zoneName,
            "note": note,
            "visibility": visibility,
            "services": services,
            "relays": relays,
        ]
        if let trustedPeers {
            obj["trustedPeers"] = trustedPeers.map {
                [
                    "peerID": $0.peerID,
                    "displayName": $0.displayName,
                ]
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else {
            return Array("{}".utf8)
        }
        return Array(data)
    }

    static func installHooks() {
        P2PManager.browserHooks = WASIP2PBridgeHooks(
            onStart: { displayName, zoneName, note, visibility, services, relays, trustedPeers in
                WASIVirtualEnvironment.userStoppedP2P = false
                let bytes = encodeConfigJSON(
                    displayName: displayName,
                    zoneName: zoneName,
                    note: note,
                    visibility: visibility,
                    services: services,
                    relays: relays,
                    trustedPeers: trustedPeers
                )
                bytes.withUnsafeBytes { buf in
                    aftertalk_p2p_start(buf.baseAddress, Int32(buf.count))
                }
            },
            onStop: {
                WASIVirtualEnvironment.userStoppedP2P = true
                aftertalk_p2p_stop()
            },
            onUpdateConfig: { displayName, zoneName, note, visibility, services, relays in
                let bytes = encodeConfigJSON(
                    displayName: displayName,
                    zoneName: zoneName,
                    note: note,
                    visibility: visibility,
                    services: services,
                    relays: relays
                )
                bytes.withUnsafeBytes { buf in
                    aftertalk_p2p_update_config(buf.baseAddress, Int32(buf.count))
                }
            },
            onAcceptSignal: { code in
                let bytes = Array(code.utf8)
                bytes.withUnsafeBytes { buf in
                    aftertalk_p2p_accept_signal(buf.baseAddress, Int32(buf.count))
                }
            },
            onActionJSON: { json in
                let bytes = Array(json.utf8)
                bytes.withUnsafeBytes { buf in
                    aftertalk_p2p_action(buf.baseAddress, Int32(buf.count))
                }
            },
            onSendDDP: { peerID, payload in
                let idBytes = Array(peerID.utf8)
                idBytes.withUnsafeBytes { idBuf in
                    payload.withUnsafeBytes { dataBuf in
                        aftertalk_p2p_send_ddp(
                            idBuf.baseAddress,
                            Int32(idBuf.count),
                            dataBuf.baseAddress,
                            Int32(dataBuf.count)
                        )
                    }
                }
            },
            onSendControl: { peerID, payload in
                let idBytes = Array(peerID.utf8)
                idBytes.withUnsafeBytes { idBuf in
                    payload.withUnsafeBytes { dataBuf in
                        aftertalk_p2p_send_ctrl(
                            idBuf.baseAddress,
                            Int32(idBuf.count),
                            dataBuf.baseAddress,
                            Int32(dataBuf.count)
                        )
                    }
                }
            },
            makeAutoBridgeRouter: { routerConfig in
                var ports: [any RouterPort] = []
                var tapIDs: [UUID] = []
                for cfg in routerConfig.ports where cfg.kind == .etherTalk {
                    let (tapID, tapDevice) = WASIVirtualEnvironment.attachRouterFrameTap(
                        mac: WASIVirtualEnvironment.routerVirtualMAC,
                        capacity: 1024
                    )
                    tapIDs.append(tapID)
                    ports.append(EtherTalkRouterPort(
                        config: cfg,
                        device: tapDevice,
                        mac: WASIVirtualEnvironment.routerVirtualMAC,
                        probeCount: 2,
                        probeInterval: .milliseconds(10),
                        aarpTimeout: .milliseconds(120)
                    ))
                }
                let router = AppleTalkRouter(config: routerConfig, ports: ports)
                let capturedTapIDs = tapIDs
                return P2PAutoBridgeRouter(router: router) {
                    for id in capturedTapIDs {
                        WASIVirtualEnvironment.detachRouterFrameTap(id: id)
                    }
                }
            }
        )
    }

    static func handleIncomingDDP(peerID: String, payload: Data) {
        guard let mgr = P2PManager.activeInstance else { return }
        Task {
            await mgr.receiveBrowserDDP(from: peerID, payload: payload)
        }
    }

    static func handleIncomingControl(peerID: String, payload: Data) {
        guard let mgr = P2PManager.activeInstance else { return }
        Task {
            await mgr.receiveBrowserControl(from: peerID, payload: payload)
        }
    }

    static func handleIdentityJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(IncomingIdentity.self, from: data) else {
            return
        }
        NodeIdentity.hostInjectedIdentity = NodeIdentity(peerID: decoded.peerID)
    }

    static func handleStateJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(IncomingP2PState.self, from: data),
              let mgr = P2PManager.activeInstance else {
            return
        }
        let peers: [IncomingP2PState.Peer] = decoded.peers?.elements ?? []
        let mappedPeers = peers.map { p in
            WASIBrowserPeerInfo(
                peerID: p.peerId,
                displayName: p.displayName,
                zoneName: p.zoneName ?? "AfterTalk",
                transport: p.transport ?? "webrtc",
                relayed: p.relayed ?? false,
                latencyMs: p.latencyMs,
                txFrames: p.txFrames ?? 0,
                rxFrames: p.rxFrames ?? 0
            )
        }
        let directoryPeers: [IncomingP2PState.DirPeer] = decoded.directoryPeers?.elements ?? []
        let mappedDir = directoryPeers.map { d in
            DirectoryPeerCard(
                peerID: d.peerID,
                displayName: d.displayName,
                zoneName: d.zoneName ?? "",
                note: d.note ?? "",
                accessMode: d.accessMode ?? "approval",
                services: d.services ?? [],
                protocolVersion: d.protocolVersion ?? P2PProtocol.version,
                seenAt: d.seenAtMs.map { Date(timeIntervalSince1970: $0 / 1000.0) } ?? Date()
            )
        }
        let relayStatuses: [IncomingP2PState.RelayStatus] = decoded.relayStatuses?.elements ?? []
        let mappedRelays: [SignalingRelayStatus] = relayStatuses.map { r in
            let st: SignalingRelayStatus.State = SignalingRelayStatus.State(rawValue: r.state) ?? .disconnected
            let lastConn = r.lastConnectedAt.map { Date(timeIntervalSince1970: $0 / 1000.0) }
            return SignalingRelayStatus(
                url: r.url,
                state: st,
                lastError: r.lastError,
                lastConnectedAt: lastConn,
                eventsReceived: r.eventsReceived ?? 0,
                eventsPublished: r.eventsPublished ?? 0
            )
        }
        let bc = decoded.broadcastChannelAvailable ?? false
        let rtc = decoded.webrtcAvailable ?? true
        Task {
            await mgr.applyBrowserBridgeUpdate(
                peers: mappedPeers,
                directoryPeers: mappedDir,
                relayStatuses: mappedRelays,
                broadcastChannelAvailable: bc,
                webrtcAvailable: rtc
            )
        }
    }

    static func handleInboxJSON(_ json: String) {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(IncomingInboxPayload.self, from: data),
              let mgr = P2PManager.activeInstance else {
            return
        }
        let msg = WASIIncomingInboxMessage(
            kind: decoded.kind,
            fromPeerID: decoded.fromPeerID,
            displayName: decoded.displayName ?? "",
            zoneName: decoded.zoneName ?? "",
            note: decoded.note ?? "",
            inviteToken: decoded.inviteToken,
            viaDirectory: decoded.viaDirectory == true,
            protocolVersion: decoded.protocolVersion ?? P2PProtocol.version,
            isFresh: decoded.isFresh == true
        )
        Task {
            await mgr.applyBrowserInboxMessage(msg)
        }
    }
}

// MARK: - C ABI Exports Called by JS Host (`aftertalk-host.mjs`)

private func vnetUTF8(_ ptr: UnsafeRawPointer?, _ len: Int32) -> String {
    guard let ptr, len > 0 else { return "" }
    return String(decoding: UnsafeRawBufferPointer(start: ptr, count: Int(len)), as: UTF8.self)
}

@_expose(wasm, "aftertalk_vnet_on_tcp_accept")
@_cdecl("aftertalk_vnet_on_tcp_accept")
func aftertalk_vnet_on_tcp_accept(
    _ listenerId: Int32,
    _ connId: Int32,
    _ hostPtr: UnsafeRawPointer?,
    _ hostLen: Int32,
    _ port: Int32
) {
    let host = vnetUTF8(hostPtr, hostLen)
    WASIVNetRegistry.shared.onTCPAccept(
        listenerId: listenerId,
        connId: connId,
        remoteHost: host,
        remotePort: UInt16(clamping: max(0, port))
    )
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_vnet_on_tcp_connected")
@_cdecl("aftertalk_vnet_on_tcp_connected")
func aftertalk_vnet_on_tcp_connected(_ connId: Int32, _ ok: Int32) {
    WASIVNetRegistry.shared.onTCPConnected(connId: connId, ok: ok != 0)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_vnet_on_tcp_data")
@_cdecl("aftertalk_vnet_on_tcp_data")
func aftertalk_vnet_on_tcp_data(
    _ connId: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    guard let dataPtr, dataLen > 0 else { return }
    let data = Data(bytes: dataPtr, count: Int(dataLen))
    WASIVNetRegistry.shared.onTCPData(connId: connId, data: data)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_vnet_on_tcp_close")
@_cdecl("aftertalk_vnet_on_tcp_close")
func aftertalk_vnet_on_tcp_close(_ connId: Int32, _ isError: Int32) {
    WASIVNetRegistry.shared.onTCPClose(connId: connId, isError: isError != 0)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_vnet_on_udp_data")
@_cdecl("aftertalk_vnet_on_udp_data")
func aftertalk_vnet_on_udp_data(
    _ sockId: Int32,
    _ hostPtr: UnsafeRawPointer?,
    _ hostLen: Int32,
    _ port: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    guard let dataPtr, dataLen >= 0 else { return }
    let host = vnetUTF8(hostPtr, hostLen)
    let data = dataLen > 0 ? Data(bytes: dataPtr, count: Int(dataLen)) : Data()
    WASIVNetRegistry.shared.onUDPData(
        sockId: sockId,
        srcHost: host,
        srcPort: UInt16(clamping: max(0, port)),
        data: data
    )
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_vnet_on_macip_rx")
@_cdecl("aftertalk_vnet_on_macip_rx")
func aftertalk_vnet_on_macip_rx(_ pktPtr: UnsafeRawPointer?, _ pktLen: Int32) {
    guard let pktPtr, pktLen >= 20 else { return }
    let raw = Data(bytes: pktPtr, count: Int(pktLen))
    WASIVNetRegistry.shared.onMacIPRx(raw)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_vnet_on_http_fetch_done")
@_cdecl("aftertalk_vnet_on_http_fetch_done")
func aftertalk_vnet_on_http_fetch_done(
    _ reqId: Int32,
    _ status: Int32,
    _ contentTypePtr: UnsafeRawPointer?,
    _ contentTypeLen: Int32,
    _ bodyPtr: UnsafeRawPointer?,
    _ bodyLen: Int32,
    _ errPtr: UnsafeRawPointer?,
    _ errLen: Int32
) {
    let ct = vnetUTF8(contentTypePtr, contentTypeLen)
    let body = (bodyPtr != nil && bodyLen > 0) ? Data(bytes: bodyPtr!, count: Int(bodyLen)) : Data()
    let errStr = vnetUTF8(errPtr, errLen)
    WASIVNetRegistry.shared.resolveHTTPWaiter(
        reqId: reqId,
        response: WASIVNetHTTPResponse(
            status: Int(status),
            contentType: ct.isEmpty ? "text/html; charset=utf-8" : ct,
            body: body,
            error: errStr.isEmpty ? nil : errStr
        )
    )
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_p2p_set_identity")
@_cdecl("aftertalk_p2p_set_identity")
func aftertalk_p2p_set_identity(_ jsonPtr: UnsafeRawPointer?, _ jsonLen: Int32) {
    let json = vnetUTF8(jsonPtr, jsonLen)
    WASIP2PBridge.handleIdentityJSON(json)
}

@_expose(wasm, "aftertalk_p2p_on_state_json")
@_cdecl("aftertalk_p2p_on_state_json")
func aftertalk_p2p_on_state_json(_ jsonPtr: UnsafeRawPointer?, _ jsonLen: Int32) {
    let json = vnetUTF8(jsonPtr, jsonLen)
    WASIP2PBridge.handleStateJSON(json)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

@_expose(wasm, "aftertalk_p2p_on_inbox_json")
@_cdecl("aftertalk_p2p_on_inbox_json")
func aftertalk_p2p_on_inbox_json(_ jsonPtr: UnsafeRawPointer?, _ jsonLen: Int32) {
    let json = vnetUTF8(jsonPtr, jsonLen)
    WASIP2PBridge.handleInboxJSON(json)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

/// Delivers one inbound raw Long-Header AppleTalk DDP datagram (`13...599` bytes) from a
/// browser WebRTC `"ddp"` DataChannel or same-browser `BroadcastChannel` peer into WASI
/// `P2PManager` and pumps pending `AppleTalkRouter` / `P2PRouterPort` tasks immediately.
@_expose(wasm, "aftertalk_p2p_on_ddp_rx")
@_cdecl("aftertalk_p2p_on_ddp_rx")
func aftertalk_p2p_on_ddp_rx(
    _ peerIdPtr: UnsafeRawPointer?,
    _ peerIdLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    guard let dataPtr, dataLen >= 13 else { return }
    let peerID = vnetUTF8(peerIdPtr, peerIdLen)
    guard !peerID.isEmpty else { return }
    let payload = Data(bytes: dataPtr, count: Int(dataLen))
    WASIP2PBridge.handleIncomingDDP(peerID: peerID, payload: payload)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

/// Delivers one inbound UTF-8 JSON `P2PControlMessage` from a browser WebRTC `"ctrl"`
/// DataChannel or same-browser `BroadcastChannel` control stream into WASI `P2PManager`.
@_expose(wasm, "aftertalk_p2p_on_ctrl_rx")
@_cdecl("aftertalk_p2p_on_ctrl_rx")
func aftertalk_p2p_on_ctrl_rx(
    _ peerIdPtr: UnsafeRawPointer?,
    _ peerIdLen: Int32,
    _ dataPtr: UnsafeRawPointer?,
    _ dataLen: Int32
) {
    guard let dataPtr, dataLen > 0 else { return }
    let peerID = vnetUTF8(peerIdPtr, peerIdLen)
    guard !peerID.isEmpty else { return }
    let payload = Data(bytes: dataPtr, count: Int(dataLen))
    WASIP2PBridge.handleIncomingControl(peerID: peerID, payload: payload)
    _ = ReactorExecutor.shared.poll(budget: 2_000)
}

#endif

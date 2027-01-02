// AURPUDPSocket.swift
// AppleTalkCore
//
// The UDP socket that all AURP peers of one local port share.

#if !os(WASI)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Logging
import Utilities

private let aurpSocketLogger = Logger(label: "com.codebutler.aftertalk.aurp.udp")

/// One peer's place on an ``AURPUDPSocket``: who the peer is, and who gets its packets.
final class AURPUDPEndpoint: Sendable {
    private struct State {
        var configured: sockaddr_in?
        var learnedPeer: sockaddr_in?
    }

    private let state: Locked<State>
    /// The configured peer, or `nil` for a passive link that takes the first one to introduce itself.
    var configuredPeer: sockaddr_in? { state.withLock { $0.configured } }
    let onPacket: @Sendable (Data) -> Void

    init(peer: sockaddr_in?, onPacket: @escaping @Sendable (Data) -> Void) {
        state = Locked(State(configured: peer))
        self.onPacket = onPacket
    }

    /// Where to send; `nil` while no peer is configured and none has introduced itself.
    var currentPeer: sockaddr_in? {
        state.withLock { $0.configured ?? $0.learnedPeer }
    }

    /// Takes a new address of the configured peer.
    /// - Returns: `false` if it has that one already.
    func movePeer(to address: in_addr) -> Bool {
        state.withLock { state in
            guard let old = state.configured, old.sin_addr.s_addr != address.s_addr else { return false }
            state.configured?.sin_addr = address
            return true
        }
    }

    /// Forgets a peer that introduced itself, so that another one can. A configured peer stays.
    func releaseLearnedPeer() {
        state.withLock { $0.learnedPeer = nil }
    }

    /// Whether `sender` is the peer that introduced itself earlier.
    func hasLearned(_ sender: sockaddr_in) -> Bool {
        state.withLock { state in
            state.learnedPeer.map { $0.sin_addr.s_addr == sender.sin_addr.s_addr && $0.sin_port == sender.sin_port } ?? false
        }
    }

    /// Takes `sender` as the peer, if this link still waits for one and `data` introduces it.
    ///
    /// AURP has no authentication, so a sender must not be able to redirect the tunnel with an
    /// arbitrary datagram. Only a valid `Open-Req` (AIR 3.0.1 `CODE:3` `0x4ed0`) introduces a
    /// peer; from then on only its address and port are accepted until ``releaseLearnedPeer()``.
    func learn(_ sender: sockaddr_in, from data: Data) -> Bool {
        state.withLock { state in
            guard state.configured == nil, state.learnedPeer == nil,
                  let packet = AURPPacket.decode(data), AURPPeerSession.isValidOpenRequest(packet) else {
                return false
            }
            state.learnedPeer = sender
            return true
        }
    }
}

/// A UDP socket on one local port, shared by every AURP link of the process that uses that port.
///
/// RFC 1504 gives AURP one well-known UDP port (387), to which all peers send. Packets are told
/// apart by their sender. With one socket per link, the kernel would hand every packet to only
/// one of them, which drops those of all other peers.
final class AURPUDPSocket: Sendable {
    /// The open and closing sockets of this process, by the local port they were asked for.
    /// Sockets on an ephemeral port are not listed; each link has its own.
    private static let registry = Locked<[UInt16: AURPUDPSocket]>([:])

    private struct State {
        var descriptor: Int32
        var endpoints: [AURPUDPEndpoint]
        var isClosing = false
        var closeWaiters: [CheckedContinuation<Void, Never>] = []
        var source: SourceBox<any DispatchSourceRead>?
    }
    private let state: Locked<State>
    private let registeredPort: UInt16?

    // MARK: - Attaching links

    /// Adds `endpoint` to the socket for `localPort`, which is opened if this process has none.
    /// - Parameter needsPort: Fail if `localPort` can't be had, rather than take another port.
    static func attach(_ endpoint: AURPUDPEndpoint, localPort: UInt16, needsPort: Bool = false) async throws -> AURPUDPSocket {
        while true {
            enum Step {
                case attached(AURPUDPSocket)
                case wait(for: AURPUDPSocket)
            }
            let step: Step = try registry.withLock { registry in
                if localPort != 0, let existing = registry[localPort] {
                    return existing.add(endpoint) ? .attached(existing) : .wait(for: existing)
                }
                let (descriptor, isRequestedPort) = try openDescriptor(localPort: localPort, needsPort: needsPort)
                let registeredPort = isRequestedPort && localPort != 0 ? localPort : nil
                let socket = AURPUDPSocket(descriptor: descriptor, registeredPort: registeredPort, endpoint: endpoint)
                if let registeredPort { registry[registeredPort] = socket }
                socket.startReading(from: descriptor)
                return .attached(socket)
            }
            switch step {
            case .attached(let socket):
                return socket
            case .wait(let closing):
                // The kernel still holds the port for the old socket.
                await closing.waitUntilClosed()
            }
        }
    }

    private init(descriptor: Int32, registeredPort: UInt16?, endpoint: AURPUDPEndpoint) {
        state = Locked(State(descriptor: descriptor, endpoints: [endpoint]))
        self.registeredPort = registeredPort
    }

    private func add(_ endpoint: AURPUDPEndpoint) -> Bool {
        state.withLock { state in
            guard !state.isClosing else { return false }
            state.endpoints.append(endpoint)
            return true
        }
    }

    /// Removes a link. Returns `true` if it was the last one, so that the socket now closes.
    @discardableResult
    func detach(_ endpoint: AURPUDPEndpoint) -> Bool {
        let lastSource: SourceBox<any DispatchSourceRead>? = state.withLock { state in
            state.endpoints.removeAll { $0 === endpoint }
            guard state.endpoints.isEmpty, !state.isClosing else { return nil }
            state.isClosing = true
            let last = state.source
            state.source = nil
            return last
        }
        lastSource?.value.cancel()
        return lastSource != nil
    }

    /// Returns once the socket is closed and its port free.
    func waitUntilClosed() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyClosed = state.withLock { state in
                if state.descriptor < 0 { return true }
                state.closeWaiters.append(continuation)
                return false
            }
            if alreadyClosed { continuation.resume() }
        }
    }

    // MARK: - Packets

    private func startReading(from descriptor: Int32) {
        let queue = DispatchQueue(label: "com.codebutler.aftertalk.aurp.rx", qos: .userInitiated)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readAvailable() }
        // Closing only here keeps the descriptor valid while the event handler reads from it.
        source.setCancelHandler { [self] in finishClosing() }
        let box = SourceBox(source as any DispatchSourceRead)
        state.withLock { $0.source = box }
        source.resume()
    }

    private func finishClosing() {
        let waiters = Self.registry.withLock { registry in
            if let registeredPort { registry[registeredPort] = nil }
            return state.withLock { state in
                Self.closeDescriptor(state.descriptor)
                state.descriptor = -1
                let waiters = state.closeWaiters
                state.closeWaiters = []
                return waiters
            }
        }
        for waiter in waiters { waiter.resume() }
    }

    private func readAvailable() {
        let descriptor = state.withLock { $0.descriptor }
        guard descriptor >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = unsafe withMutableByteBuffer(&buffer) { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return unsafe withMutableSockAddr(&sender) { address in
                    #if canImport(Darwin)
                    return unsafe Darwin.recvfrom(descriptor, base, raw.count, 0, address, &senderLength)
                    #elseif canImport(Glibc)
                    return unsafe Glibc.recvfrom(descriptor, base, raw.count, 0, address, &senderLength)
                    #endif
                }
            }
            if received > 0 {
                let data = Data(buffer.prefix(received))
                receiver(of: data, from: sender)?.onPacket(data)
            } else if received < 0, errno != EINTR {
                return
            }
        }
    }

    /// The link that a packet belongs to, or `nil` to drop it.
    private func receiver(of data: Data, from sender: sockaddr_in) -> AURPUDPEndpoint? {
        let endpoints = state.withLock { $0.endpoints }
        let sameHost = endpoints.filter { $0.configuredPeer?.sin_addr.s_addr == sender.sin_addr.s_addr }
        if let exact = sameHost.first(where: { $0.configuredPeer?.sin_port == sender.sin_port })
            ?? endpoints.first(where: { $0.hasLearned(sender) }) {
            return exact
        }
        // A router without the right to use port 387 sends from another port than it is configured
        // with. Among several peers at one address, that one cannot be told from the others.
        if !sameHost.isEmpty { return sameHost.count == 1 ? sameHost[0] : nil }
        return endpoints.first { $0.learn(sender, from: data) }
    }

    /// Sends one packet to `peer`.
    func send(_ data: Data, to peer: sockaddr_in) throws {
        // Under the lock, so that the descriptor cannot be closed, and its number reused, meanwhile.
        // The socket is non-blocking.
        let failure: Int32? = try state.withLock { state in
            guard state.descriptor >= 0 else { throw AURPError.notOpen }
            var target = peer
            while true {
                let sent = unsafe data.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return unsafe withSockAddr(&target) { address in
                        #if canImport(Darwin)
                        return unsafe Darwin.sendto(state.descriptor, base, raw.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                        #elseif canImport(Glibc)
                        return unsafe Glibc.sendto(state.descriptor, base, raw.count, 0, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                        #endif
                    }
                }
                if sent >= 0 { return nil }
                if errno != EINTR { return errno }
            }
        }
        // A full send buffer loses the packet, as a busy network would.
        guard let failure, failure != EAGAIN, failure != EWOULDBLOCK, failure != ENOBUFS else { return }
        throw AURPError.socketFailed(operation: "sendto", errno: failure)
    }

    // MARK: - Opening

    /// Opens a non-blocking socket on `localPort`.
    ///
    /// If port 387 needs more rights, or another program has it, the socket gets an ephemeral
    /// port instead: this side can then still reach a peer, which answers to the port it hears from.
    /// With `needsPort`, where the peer has to come here, that is an error.
    private static func openDescriptor(localPort: UInt16, needsPort: Bool) throws -> (descriptor: Int32, isRequestedPort: Bool) {
        #if canImport(Darwin)
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let descriptor = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard descriptor >= 0 else { throw AURPError.socketFailed(operation: "socket", errno: errno) }

        do {
            // No SO_REUSEADDR or SO_REUSEPORT: Linux would let a second program bind the same UDP
            // port, and hand it all the packets that belong to the first.
            var isRequestedPort = true
            if !bind(descriptor, port: localPort) {
                let error = errno
                if needsPort, [EACCES, EPERM, EADDRINUSE].contains(error) {
                    throw AURPError.listenPortUnavailable(port: localPort, errno: error)
                }
                guard localPort == AURPConstants.defaultPort, [EACCES, EPERM, EADDRINUSE].contains(error) else {
                    throw AURPError.socketFailed(operation: "bind(\(localPort))", errno: error)
                }
                aurpSocketLogger.info("AURP bind on UDP \(localPort) unavailable (errno \(error)); falling back to ephemeral port")
                guard bind(descriptor, port: 0) else {
                    throw AURPError.socketFailed(operation: "bind", errno: errno)
                }
                isRequestedPort = false
            }
            let flags = fcntl(descriptor, F_GETFL, 0)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw AURPError.socketFailed(operation: "fcntl(O_NONBLOCK)", errno: errno)
            }
            return (descriptor, isRequestedPort)
        } catch {
            closeDescriptor(descriptor)
            throw error
        }
    }

    private static func bind(_ descriptor: Int32, port: UInt16) -> Bool {
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_ANY).bigEndian)
        return unsafe withSockAddr(&address) { pointer -> Bool in
            #if canImport(Darwin)
            return unsafe Darwin.bind(descriptor, pointer, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            #elseif canImport(Glibc)
            return unsafe Glibc.bind(descriptor, pointer, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            #endif
        }
    }

    private static func closeDescriptor(_ descriptor: Int32) {
        #if canImport(Darwin)
        Darwin.close(descriptor)
        #elseif canImport(Glibc)
        Glibc.close(descriptor)
        #endif
    }
}
#endif

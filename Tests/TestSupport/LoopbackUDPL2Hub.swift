// LoopbackUDPL2Hub.swift
// TestSupport

#if !os(WASI)

import AppleTalkCore
import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Rootless localhost UDP L2 forwarding hub bound directly to an OS-assigned ephemeral
/// port (`127.0.0.1:0`).
///
/// Eliminates probe-close-rebind TOCTOU `EADDRINUSE` races under parallel `swift test`
/// runs: the hub socket and every `UDPEthernetDevice` client bind port `0` directly and
/// keep their sockets open for the entire test lifetime. Mirrors `scripts/vm-lab/l2_hub.py`
/// (`AFTL2REG` registration, `AFTL2BYE` deregistration, raw L2 frame flooding) using
/// `O_NONBLOCK` + `DispatchSource.makeReadSource` off Swift's cooperative thread pool.
public final class LoopbackUDPL2Hub: @unchecked Sendable {
    private struct PeerWaiter {
        let target: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    public let port: UInt16

    private let queue: DispatchQueue
    private let source: any DispatchSourceRead
    private let lock = NSLock()
    private var stopped = false
    private var peers: [UInt16: sockaddr_in] = [:]
    private var registrations = 0
    private var markWaiters: [CheckedContinuation<Bool, Never>] = []
    private let descriptor: Int32
    private static let mark = Array("AFTL2MARK".utf8)
    private var nextWaiterID: UInt64 = 0
    private var peerWaiters: [UInt64: PeerWaiter] = [:]
    private var cancelledWaiters: Set<UInt64> = []

    public init() throws {
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let fd = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard fd >= 0 else {
            throw UDPEthernetError.socketFailed(operation: "hub-socket", errno: errno)
        }

        do {
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    #if canImport(Darwin)
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #elseif canImport(Glibc)
                    Glibc.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    #endif
                }
            }
            guard bindRes == 0 else {
                throw UDPEthernetError.socketFailed(operation: "hub-bind", errno: errno)
            }

            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    #if canImport(Darwin)
                    Darwin.getsockname(fd, sockPtr, &len)
                    #elseif canImport(Glibc)
                    Glibc.getsockname(fd, sockPtr, &len)
                    #endif
                }
            }
            guard nameRes == 0 else {
                throw UDPEthernetError.socketFailed(operation: "hub-getsockname", errno: errno)
            }
            let assignedPort = UInt16(bigEndian: bound.sin_port)

            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw UDPEthernetError.socketFailed(operation: "hub-nonblock", errno: errno)
            }

            let q = DispatchQueue(label: "com.codebutler.aftertalk.test.udphub.\(assignedPort)", qos: .userInteractive)
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: q)
            self.port = assignedPort
            self.descriptor = fd
            self.queue = q
            self.source = src

            src.setEventHandler { [weak self] in
                self?.drainReadable(fd: fd)
            }
            src.setCancelHandler {
                #if canImport(Darwin)
                _ = Darwin.close(fd)
                #elseif canImport(Glibc)
                _ = Glibc.close(fd)
                #endif
            }
            src.resume()
        } catch {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #elseif canImport(Glibc)
            _ = Glibc.close(fd)
            #endif
            throw error
        }
    }

    deinit {
        stop()
    }

    /// Suspends until at least `target` peers have registered with the hub (via `AFTL2REG`
    /// or a data frame), or `timeout` elapses.
    public func waitForPeerCount(_ target: Int, timeout: Duration = .seconds(3)) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.waitUntilPeerCount(target)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// How many devices have joined so far.
    public var registrationCount: Int { withStateLock { registrations } }

    /// True when every device has said that it leaves, counting only what was sent before this call. A
    /// program that ends without closing its device never says so.
    public func everyDeviceHasLeft() async -> Bool {
        await withCheckedContinuation { continuation in
            let stopped = withStateLock {
                if !self.stopped { markWaiters.append(continuation) }
                return self.stopped
            }
            guard !stopped else { return continuation.resume(returning: false) }
            // The socket keeps datagrams in order, so all earlier ones are handled once this one arrives.
            var address = sockaddr_in()
            #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
            _ = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, Self.mark, Self.mark.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    public func stop() {
        let (shouldCancel, woken): (Bool, [CheckedContinuation<Bool, Never>]) = withStateLock {
            guard !stopped else { return (false, []) }
            stopped = true
            let pending = peerWaiters.values.map(\.continuation) + markWaiters
            peerWaiters.removeAll()
            markWaiters.removeAll()
            cancelledWaiters.removeAll()
            return (true, pending)
        }
        for cont in woken {
            cont.resume(returning: false)
        }
        if shouldCancel {
            source.cancel()
        }
    }

    private func withStateLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func waitUntilPeerCount(_ target: Int) async -> Bool {
        let id: UInt64 = withStateLock {
            nextWaiterID += 1
            return nextWaiterID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Bool? = withStateLock {
                    if peers.count >= target { return true }
                    if stopped || cancelledWaiters.remove(id) != nil { return false }
                    peerWaiters[id] = PeerWaiter(target: target, continuation: continuation)
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            let pending: CheckedContinuation<Bool, Never>? = withStateLock {
                if let waiter = peerWaiters.removeValue(forKey: id) {
                    return waiter.continuation
                }
                cancelledWaiters.insert(id)
                return nil
            }
            pending?.resume(returning: false)
        }
    }

    private func drainReadable(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: UDPEthernetSpec.maxReceiveBufferSize)
        while true {
            var sender = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &sender) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        #if canImport(Darwin)
                        Darwin.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                        #elseif canImport(Glibc)
                        Glibc.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                        #endif
                    }
                }
            }
            if n < 0 {
                break
            }
            let senderPort = UInt16(bigEndian: sender.sin_port)
            guard senderPort > 0 else { continue }
            let packet = Data(buffer.prefix(n))

            if senderPort == port {
                let (waiters, isEmpty) = withStateLock {
                    defer { markWaiters = [] }
                    return (markWaiters, peers.isEmpty)
                }
                for waiter in waiters { waiter.resume(returning: isEmpty) }
                continue
            }

            if packet == UDPEthernetSpec.deregistrationMagic {
                withStateLock { _ = peers.removeValue(forKey: senderPort) }
                continue
            }

            let (targets, woken): ([sockaddr_in], [CheckedContinuation<Bool, Never>]) = withStateLock {
                guard !stopped else { return ([], []) }
                if peers.updateValue(sender, forKey: senderPort) == nil { registrations += 1 }
                var toWake: [CheckedContinuation<Bool, Never>] = []
                for (id, waiter) in peerWaiters where peers.count >= waiter.target {
                    peerWaiters.removeValue(forKey: id)
                    toWake.append(waiter.continuation)
                }
                if packet == UDPEthernetSpec.registrationMagic || n < UDPEthernetSpec.minimumEthernetFrameLength {
                    return ([], toWake)
                }
                let others = peers.compactMap { (p, addr) in p == senderPort ? nil : addr }
                return (others, toWake)
            }

            for cont in woken {
                cont.resume(returning: true)
            }

            guard !targets.isEmpty else { continue }
            buffer.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                for var dest in targets {
                    _ = withUnsafePointer(to: &dest) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            #if canImport(Darwin)
                            Darwin.sendto(fd, base, n, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            #elseif canImport(Glibc)
                            Glibc.sendto(fd, base, n, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            #endif
                        }
                    }
                }
            }
        }
    }
}

#endif

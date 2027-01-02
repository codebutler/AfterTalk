#if os(Linux)
public import Foundation
import Glibc
import Logging
import NIOConcurrencyHelpers

/// AF_PACKET raw socket device for raw Ethernet I/O on Linux.
/// Conforms to RawEthernetIO for use with NIO.
///
/// `Sendable` without a check: `init` sets the socket up before anyone else has it. Afterwards `fd` and
/// `pendingFrames` are only used while holding `lock`, and the rest does not change.
public final class AFPacketDevice: RawEthernetIO, IPv4FilteringDevice, @unchecked Sendable {
    public enum AFPacketError: Swift.Error {
        case socketCreationFailed(Int32)
        case bindFailed(Int32)
        case interfaceNotFound(String)
        case setPromiscuousFailed(Int32)
        case setNonBlockingFailed(Int32)
        case readFailed(Int32)
        case writeFailed(Int32)
        case notOpen
        case filterFailed(Int32)
    }

    private let logger = Logger(label: "com.codebutler.aftertalk.afpacket")
    private let lock = NIOLock()
    private var fd: Int32 = -1
    /// Owns and closes the socket.
    private let readWaiter: DescriptorReadWaiter
    private var pendingFrames: [Data] = []
    /// Linux does not give a socket its own frames, but the loopback interface and a reflecting link do.
    private let sentFrames = SentFrames()
    private var interfaceIndex: Int32 = 0
    private(set) var interfaceName: String
    private let bufferSize = 65536
    private let maxFramesPerRead = 64

    // MARK: - RawEthernetIO

    public var fileDescriptor: Int32 {
        lock.withLock { fd }
    }

    public init(interfaceName: String, promiscuous: Bool = true, enableSNAPFilter: Bool = true) throws {
        self.interfaceName = interfaceName

        // Create AF_PACKET socket for raw Ethernet access
        // ETH_P_ALL (0x0003) captures all protocols
        let sock = socket(AF_PACKET, Int32(SOCK_RAW.rawValue), Int32(hostToNetworkShort(UInt16(ETH_P_ALL))))
        if sock < 0 {
            throw AFPacketError.socketCreationFailed(errno)
        }
        self.fd = sock
        self.readWaiter = DescriptorReadWaiter(descriptor: sock, label: "com.codebutler.aftertalk.afpacket.wait")

        do {
            // Get interface index using standard POSIX if_nametoindex (avoids undersized ifreq stack smash)
            self.interfaceIndex = try getInterfaceIndex(interfaceName)

            // Bind to the specific interface
            try bindToInterface()

            // Set non-blocking mode
            try setNonBlocking()

            // Enable promiscuous mode if requested
            if promiscuous {
                try setPromiscuousMode()
            }

            // Set up BPF filter for AppleTalk/SNAP frames if requested
            if enableSNAPFilter {
                try configureSNAPFilter()
            }
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    public func close() {
        lock.withLock {
            fd = -1
            pendingFrames.removeAll()
        }
        readWaiter.close()
    }

    /// Reads never block, so a reader that found nothing waits here until a frame arrives.
    public func waitForFrames(until deadline: ContinuousClock.Instant?) async throws -> Bool {
        if lock.withLock({ !pendingFrames.isEmpty }) { return true }
        return try await readWaiter.wait(until: deadline)
    }

    /// Read a single frame (non-blocking). Returns nil if no data available.
    public func readFrame() throws -> Data? {
        if let buffered = lock.withLock({ () -> Data? in
            pendingFrames.isEmpty ? nil : pendingFrames.removeFirst()
        }) {
            return buffered
        }
        let frames = try readFrames()
        guard let first = frames.first else {
            return nil
        }
        if frames.count > 1 {
            lock.withLock {
                pendingFrames.append(contentsOf: frames.dropFirst())
            }
        }
        return first
    }

    /// Read available frames (non-blocking, bounded to maxFramesPerRead), without this
    /// device's own. Returns empty array if no data.
    public func readFrames() throws -> [Data] {
        let (currentFD, buffered) = lock.withLock { () -> (Int32, [Data]) in
            let drained = pendingFrames
            pendingFrames.removeAll()
            return (fd, drained)
        }
        guard currentFD >= 0 else { throw AFPacketError.notOpen }

        var frames = buffered
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        // Read up to maxFramesPerRead frames until EAGAIN to avoid starvation under heavy traffic
        for _ in 0..<maxFramesPerRead {
            var bytesRead = -1
            while true {
                bytesRead = unsafe Glibc.read(currentFD, &buffer, bufferSize)
                if bytesRead < 0 && errno == EINTR { continue }
                break
            }

            if bytesRead < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    break  // No more data available
                }
                // Reported once when the interface goes down (packet(7), ERRORS). The socket goes on
                // working when the interface is up again, so reception must not end here.
                if err == ENETDOWN {
                    break
                }
                if !frames.isEmpty {
                    break
                }
                throw AFPacketError.readFailed(err)
            }
            if bytesRead == 0 {
                break
            }

            // Each read returns a complete frame
            let frame = Data(buffer.prefix(bytesRead))
            if !sentFrames.contains(frame) { frames.append(frame) }
        }

        return frames
    }

    public func writeFrame(_ frame: Data) throws {
        guard !frame.isEmpty else { return }
        sentFrames.record(frame)

        // Build sockaddr_ll for the destination
        var addr = sockaddr_ll()
        addr.sll_family = UInt16(AF_PACKET)
        addr.sll_ifindex = interfaceIndex
        addr.sll_halen = 6
        addr.sll_protocol = UInt16(hostToNetworkShort(UInt16(ETH_P_ALL)))

        // Copy destination MAC from frame (first 6 bytes, slice-safe via startIndex)
        if frame.count >= 6 {
            let start = frame.startIndex
            withUnsafeMutableBytes(of: &addr.sll_addr) { ptr in
                for i in 0..<6 {
                    unsafe ptr[i] = frame[start + i]
                }
            }
        }

        // Holds the lock while it sends, which doesn't block: after a close, the number may belong to another file.
        try lock.withLock {
            guard fd >= 0 else { throw AFPacketError.notOpen }
            while true {
                let written = unsafe frame.withUnsafeBytes { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return withUnsafePointer(to: &addr) { addrPtr in
                        unsafe addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            unsafe sendto(fd, base, frame.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_ll>.size))
                        }
                    }
                }
                if written >= 0 { return }
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS { return }
                throw AFPacketError.writeFailed(err)
            }
        }
    }

    // MARK: - Private Configuration

    private func getInterfaceIndex(_ name: String) throws -> Int32 {
        let idx = name.withCString { unsafe if_nametoindex($0) }
        guard idx != 0, let signedIdx = Int32(exactly: idx) else {
            throw AFPacketError.interfaceNotFound(name)
        }
        return signedIdx
    }

    private func bindToInterface() throws {
        var addr = sockaddr_ll()
        addr.sll_family = UInt16(AF_PACKET)
        addr.sll_protocol = UInt16(hostToNetworkShort(UInt16(ETH_P_ALL)))
        addr.sll_ifindex = interfaceIndex

        let result = withUnsafePointer(to: &addr) { ptr in
            unsafe ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                unsafe bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_ll>.size))
            }
        }

        if result < 0 {
            throw AFPacketError.bindFailed(errno)
        }
    }

    private func setNonBlocking() throws {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags < 0 {
            throw AFPacketError.setNonBlockingFailed(errno)
        }
        if fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 {
            throw AFPacketError.setNonBlockingFailed(errno)
        }
    }

    private func setPromiscuousMode() throws {
        var mreq = packet_mreq()
        mreq.mr_ifindex = interfaceIndex
        mreq.mr_type = UInt16(PACKET_MR_PROMISC)

        let result = unsafe setsockopt(
            fd,
            SOL_PACKET,
            PACKET_ADD_MEMBERSHIP,
            &mreq,
            socklen_t(MemoryLayout<packet_mreq>.size)
        )

        if result < 0 {
            logger.warning("Failed to enable promiscuous mode on \(interfaceName): errno=\(errno)")
        }
    }

    public func setFilter(_ filter: IPv4FrameFilter) throws {
        var filter = filter.instructions.map {
            sock_filter(code: $0.code, jt: $0.ifTrue, jf: $0.ifFalse, k: $0.operand)
        }
        try lock.withLock {
            guard fd >= 0 else { throw AFPacketError.notOpen }
            // Takes the place of the filter before it (socket(7), SO_ATTACH_FILTER).
            guard attach(&filter) >= 0 else { throw AFPacketError.filterFailed(errno) }
        }
    }

    private func attach(_ filter: inout [sock_filter]) -> Int32 {
        var prog = sock_fprog()
        prog.len = UInt16(filter.count)
        return filter.withUnsafeMutableBufferPointer { bufferPtr -> Int32 in
            unsafe prog.filter = bufferPtr.baseAddress
            return unsafe setsockopt(fd, SOL_SOCKET, SO_ATTACH_FILTER, &prog, socklen_t(MemoryLayout<sock_fprog>.size))
        }
    }

    private func configureSNAPFilter() throws {
        // BPF filter to accept:
        // 1. Ethernet II EtherType 0x809B (AppleTalk DDP) or 0x80F3 (AARP)
        // 2. IEEE 802.3 (length <= 1500) + LLC/SNAP (AA:AA:03) with AppleTalk OUI/PID or AARP OUI/PID
        var filter: [sock_filter] = [
            sock_filter(code: UInt16(BPF_LD | BPF_H | BPF_ABS), jt: 0, jf: 0, k: 12),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 15, jf: 0, k: 0x809B),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 14, jf: 0, k: 0x80F3),
            sock_filter(code: UInt16(BPF_JMP | BPF_JGT | BPF_K), jt: 14, jf: 0, k: 1500),
            sock_filter(code: UInt16(BPF_LD | BPF_B | BPF_ABS), jt: 0, jf: 0, k: 14),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 0, jf: 12, k: 0xAA),
            sock_filter(code: UInt16(BPF_LD | BPF_B | BPF_ABS), jt: 0, jf: 0, k: 15),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 0, jf: 10, k: 0xAA),
            sock_filter(code: UInt16(BPF_LD | BPF_B | BPF_ABS), jt: 0, jf: 0, k: 16),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 0, jf: 8, k: 0x03),
            sock_filter(code: UInt16(BPF_LD | BPF_H | BPF_ABS), jt: 0, jf: 0, k: 20),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 1, jf: 0, k: 0x809B),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 2, jf: 5, k: 0x80F3),
            sock_filter(code: UInt16(BPF_LD | BPF_W | BPF_ABS), jt: 0, jf: 0, k: 16),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 2, jf: 3, k: 0x03080007),
            sock_filter(code: UInt16(BPF_LD | BPF_W | BPF_ABS), jt: 0, jf: 0, k: 16),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 0, jf: 1, k: 0x03000000),
            sock_filter(code: UInt16(BPF_RET | BPF_K), jt: 0, jf: 0, k: UInt32.max),
            sock_filter(code: UInt16(BPF_RET | BPF_K), jt: 0, jf: 0, k: 0)
        ]

        let result = attach(&filter)

        if result < 0 {
            logger.warning("Failed to attach BPF SNAP filter on \(interfaceName): errno=\(errno)")
        }
    }
}

// MARK: - Linux-specific constants and structures

private let ETH_P_ALL: Int32 = 0x0003
private let SOL_PACKET: Int32 = 263
private let PACKET_ADD_MEMBERSHIP: Int32 = 1
private let PACKET_MR_PROMISC: Int32 = 1
private let SO_ATTACH_FILTER: Int32 = 26

// BPF instruction constants
private let BPF_LD: Int32 = 0x00
private let BPF_W: Int32 = 0x00
private let BPF_H: Int32 = 0x08
private let BPF_B: Int32 = 0x10
private let BPF_ABS: Int32 = 0x20
private let BPF_JMP: Int32 = 0x05
private let BPF_JEQ: Int32 = 0x10
private let BPF_JGT: Int32 = 0x20
private let BPF_K: Int32 = 0x00
private let BPF_RET: Int32 = 0x06

private func hostToNetworkShort(_ value: UInt16) -> UInt16 {
    value.bigEndian
}

/// packet_mreq structure for promiscuous mode
private struct packet_mreq {
    var mr_ifindex: Int32 = 0
    var mr_type: UInt16 = 0
    var mr_alen: UInt16 = 0
    var mr_address: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0)
}

/// sock_filter structure for BPF
private struct sock_filter {
    var code: UInt16
    var jt: UInt8
    var jf: UInt8
    var k: UInt32
}

/// sock_fprog structure for attaching BPF filter
@safe
private struct sock_fprog {
    var len: UInt16 = 0
    var filter: UnsafeMutablePointer<sock_filter>?
}

/// sockaddr_ll structure for AF_PACKET
private struct sockaddr_ll {
    var sll_family: UInt16 = 0
    var sll_protocol: UInt16 = 0
    var sll_ifindex: Int32 = 0
    var sll_hatype: UInt16 = 0
    var sll_pkttype: UInt8 = 0
    var sll_halen: UInt8 = 0
    var sll_addr: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0)
}
#endif

#if os(Linux)
import Foundation
import Glibc

/// AF_PACKET raw socket device for raw Ethernet I/O on Linux.
/// Conforms to RawEthernetIO for use with NIO.
public final class AFPacketDevice: RawEthernetIO, @unchecked Sendable {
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

    private var fd: Int32 = -1
    private var interfaceIndex: Int32 = 0
    private(set) var interfaceName: String
    private let bufferSize = 65536

    // MARK: - RawEthernetIO

    public var fileDescriptor: Int32 { fd }

    public init(interfaceName: String, promiscuous: Bool = true, enableSNAPFilter: Bool = true) throws {
        self.interfaceName = interfaceName

        // Create AF_PACKET socket for raw Ethernet access
        // ETH_P_ALL (0x0003) captures all protocols
        let sock = socket(AF_PACKET, Int32(SOCK_RAW.rawValue), Int32(hostToNetworkShort(UInt16(ETH_P_ALL))))
        if sock < 0 {
            throw AFPacketError.socketCreationFailed(errno)
        }
        self.fd = sock

        // Get interface index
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
    }

    deinit {
        close()
    }

    public func close() {
        if fd >= 0 {
            Glibc.close(fd)
            fd = -1
        }
    }

    /// Read a single frame (non-blocking). Returns nil if no data available.
    public func readFrame() throws -> Data? {
        let frames = try readFrames()
        return frames.first
    }

    /// Read all available frames (non-blocking). Returns empty array if no data.
    public func readFrames() throws -> [Data] {
        guard fd >= 0 else { throw AFPacketError.notOpen }

        var frames: [Data] = []
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        // Read multiple frames in a loop until EAGAIN
        while true {
            let bytesRead = Glibc.read(fd, &buffer, bufferSize)

            if bytesRead < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break  // No more data available
                }
                throw AFPacketError.readFailed(errno)
            }
            if bytesRead == 0 {
                break
            }

            // Each read returns a complete frame
            frames.append(Data(buffer.prefix(bytesRead)))
        }

        return frames
    }

    public func writeFrame(_ frame: Data) throws {
        guard fd >= 0 else { throw AFPacketError.notOpen }

        // Build sockaddr_ll for the destination
        var addr = sockaddr_ll()
        addr.sll_family = UInt16(AF_PACKET)
        addr.sll_ifindex = interfaceIndex
        addr.sll_halen = 6
        addr.sll_protocol = UInt16(hostToNetworkShort(UInt16(ETH_P_ALL)))

        // Copy destination MAC from frame (first 6 bytes)
        if frame.count >= 6 {
            withUnsafeMutableBytes(of: &addr.sll_addr) { ptr in
                for i in 0..<6 {
                    ptr[i] = frame[i]
                }
            }
        }

        let written = frame.withUnsafeBytes { ptr -> Int in
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    sendto(fd, ptr.baseAddress, frame.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_ll>.size))
                }
            }
        }

        if written < 0 {
            throw AFPacketError.writeFailed(errno)
        }
    }

    // MARK: - Private Configuration

    private func getInterfaceIndex(_ name: String) throws -> Int32 {
        var ifr = ifreq()
        let nameBytes = Array(name.utf8)
        withUnsafeMutableBytes(of: &ifr.ifr_ifrn.ifrn_name) { rawBuffer in
            rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            nameBytes.withUnsafeBytes { srcBuffer in
                let count = min(nameBytes.count, rawBuffer.count - 1)
                rawBuffer.copyBytes(from: srcBuffer.prefix(count))
            }
        }

        if ioctl(fd, UInt(SIOCGIFINDEX), &ifr) < 0 {
            throw AFPacketError.interfaceNotFound(name)
        }

        return ifr.ifr_ifru.ifru_ivalue
    }

    private func bindToInterface() throws {
        var addr = sockaddr_ll()
        addr.sll_family = UInt16(AF_PACKET)
        addr.sll_protocol = UInt16(hostToNetworkShort(UInt16(ETH_P_ALL)))
        addr.sll_ifindex = interfaceIndex

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_ll>.size))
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

        let result = setsockopt(
            fd,
            SOL_PACKET,
            PACKET_ADD_MEMBERSHIP,
            &mreq,
            socklen_t(MemoryLayout<packet_mreq>.size)
        )

        if result < 0 {
            // Promiscuous mode might fail on some interfaces, don't throw
            // Just log it as a warning in production
        }
    }

    private func configureSNAPFilter() throws {
        // BPF filter to accept:
        // 1. EtherType 0x809B (AppleTalk DDP)
        // 2. EtherType 0x80F3 (AARP)
        // 3. SNAP frames with AppleTalk OUI (DSAP=0xAA, SSAP=0xAA, Control=0x03)
        //
        // Filter bytecode (same logic as BPFDevice):
        // ldh [12]                    ; load EtherType
        // jeq #0x809b, accept         ; AppleTalk DDP
        // jeq #0x80f3, accept         ; AARP
        // ldb [14]                    ; load DSAP
        // jne #0xaa, drop
        // ldb [15]                    ; load SSAP
        // jne #0xaa, drop
        // ldb [16]                    ; load Control
        // jeq #0x03, accept
        // drop: ret #0
        // accept: ret #-1

        var filter: [sock_filter] = [
            sock_filter(code: UInt16(BPF_LD | BPF_H | BPF_ABS), jt: 0, jf: 0, k: 12),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 7, jf: 0, k: 0x809B),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 6, jf: 0, k: 0x80F3),
            sock_filter(code: UInt16(BPF_LD | BPF_B | BPF_ABS), jt: 0, jf: 0, k: 14),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 0, jf: 5, k: 0xAA),
            sock_filter(code: UInt16(BPF_LD | BPF_B | BPF_ABS), jt: 0, jf: 0, k: 15),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 0, jf: 3, k: 0xAA),
            sock_filter(code: UInt16(BPF_LD | BPF_B | BPF_ABS), jt: 0, jf: 0, k: 16),
            sock_filter(code: UInt16(BPF_JMP | BPF_JEQ | BPF_K), jt: 0, jf: 1, k: 0x03),
            sock_filter(code: UInt16(BPF_RET | BPF_K), jt: 0, jf: 0, k: UInt32.max),
            sock_filter(code: UInt16(BPF_RET | BPF_K), jt: 0, jf: 0, k: 0)
        ]

        var prog = sock_fprog()
        prog.len = UInt16(filter.count)
        let result = filter.withUnsafeMutableBufferPointer { bufferPtr -> Int32 in
            prog.filter = bufferPtr.baseAddress
            return setsockopt(fd, SOL_SOCKET, SO_ATTACH_FILTER, &prog, socklen_t(MemoryLayout<sock_fprog>.size))
        }

        if result < 0 {
            // Filter might fail on some kernels, don't throw - we'll get all packets
        }
    }
}

// MARK: - Linux-specific constants and structures

private let ETH_P_ALL: Int32 = 0x0003
private let SIOCGIFINDEX: Int32 = 0x8933
private let SOL_PACKET: Int32 = 263
private let PACKET_ADD_MEMBERSHIP: Int32 = 1
private let PACKET_MR_PROMISC: Int32 = 1
private let SO_ATTACH_FILTER: Int32 = 26

// BPF instruction constants
private let BPF_LD: Int32 = 0x00
private let BPF_H: Int32 = 0x08
private let BPF_B: Int32 = 0x10
private let BPF_ABS: Int32 = 0x20
private let BPF_JMP: Int32 = 0x05
private let BPF_JEQ: Int32 = 0x10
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

/// Minimal ifreq structure for getting interface index
private struct ifreq {
    var ifr_ifrn: ifr_ifrn_union = ifr_ifrn_union()
    var ifr_ifru: ifr_ifru_union = ifr_ifru_union()
}

private struct ifr_ifrn_union {
    var ifrn_name: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                    CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
}

private struct ifr_ifru_union {
    var ifru_ivalue: Int32 = 0
}
#endif

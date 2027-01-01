#if !os(WASI)
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Tells which address a UDP datagram was sent to.
///
/// A socket bound to `INADDR_ANY` also gets datagrams sent to the computer's own address, and
/// `recvfrom(2)` does not say so. The kernel tells it in a control message of `recvmsg(2)`:
/// `IP_RECVDSTADDR` on macOS (`ip(4)`) and `IP_PKTINFO` on Linux (`ip(7)`).
enum DatagramDestination {
    /// Asks the kernel to report the destination of each datagram. False when it refuses.
    static func request(on socket: Int32) -> Bool {
        var one: Int32 = 1
        #if canImport(Darwin)
        return unsafe setsockopt(socket, IPPROTO_IP, IP_RECVDSTADDR, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        #else
        return unsafe setsockopt(socket, Int32(IPPROTO_IP), IP_PKTINFO, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        #endif
    }

    /// Room for the control messages of one datagram.
    static func controlBuffer() -> [UInt8] {
        [UInt8](repeating: 0, count: 128)
    }

    /// Reads one datagram. Returns what `recvmsg(2)` returns, and leaves `errno` as it set it.
    ///
    /// - Parameter destination: Set to the address the datagram was sent to, or nil when unknown.
    static func receive(
        from socket: Int32, into payload: inout [UInt8], control: inout [UInt8],
        peer: inout sockaddr_in, destination: inout in_addr?
    ) -> Int {
        var found: in_addr?
        // The pointers stay inside the nested closures, so none outlives `recvmsg`.
        let count: Int = unsafe withMutableByteBuffer(&payload) { dataRaw in
            unsafe withMutableByteBuffer(&control) { ctrlRaw in
                unsafe withMutablePointerCompat(to: &peer) { peerPtr in
                    var iov = unsafe iovec(iov_base: dataRaw.baseAddress, iov_len: dataRaw.count)
                    return unsafe withMutablePointerCompat(to: &iov) { iovPtr in
                        var msg = unsafe msghdr()
                        unsafe msg.msg_name = UnsafeMutableRawPointer(peerPtr)
                        unsafe msg.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
                        unsafe msg.msg_iov = iovPtr
                        unsafe msg.msg_iovlen = 1
                        unsafe msg.msg_control = ctrlRaw.baseAddress
                        unsafe msg.msg_controllen = .init(ctrlRaw.count)
                        let n = unsafe recvmsg(socket, &msg, 0)
                        if n > 0 {
                            found = unsafe address(in: &msg)
                        }
                        return n
                    }
                }
            }
        }
        destination = found
        return count
    }

    /// Finds the destination in the control messages of a received datagram.
    private static func address(in msg: inout msghdr) -> in_addr? {
        guard let base = unsafe msg.msg_control, unsafe msg.msg_controllen >= MemoryLayout<cmsghdr>.size else {
            return nil
        }
        let end = unsafe base.advanced(by: Int(msg.msg_controllen))
        var ptr = unsafe base
        let hdrSize = MemoryLayout<cmsghdr>.size
        #if canImport(Darwin)
        // Darwin aligns to 4 bytes, also on 64-bit: 12 bytes `cmsghdr` + 4 bytes `in_addr`.
        let align = MemoryLayout<UInt32>.size
        #else
        // glibc's `CMSG_ALIGN` aligns to `size_t`.
        let align = MemoryLayout<Int>.size
        #endif

        func alignUp(_ n: Int) -> Int {
            (n + align - 1) & ~(align - 1)
        }

        while unsafe ptr.advanced(by: hdrSize) <= end {
            let hdr = unsafe ptr.loadUnaligned(as: cmsghdr.self)
            let cmsgLen = Int(hdr.cmsg_len)
            guard cmsgLen >= hdrSize, unsafe ptr.advanced(by: cmsgLen) <= end else { break }
            let dataPtr = unsafe ptr.advanced(by: alignUp(hdrSize))
            let dataLen = cmsgLen - alignUp(hdrSize)

            #if canImport(Darwin)
            if hdr.cmsg_level == IPPROTO_IP && hdr.cmsg_type == IP_RECVDSTADDR && dataLen >= MemoryLayout<in_addr>.size {
                return unsafe dataPtr.loadUnaligned(as: in_addr.self)
            }
            #elseif canImport(Glibc)
            if hdr.cmsg_level == Int32(IPPROTO_IP) && hdr.cmsg_type == IP_PKTINFO && dataLen >= MemoryLayout<in_pktinfo>.size {
                return unsafe dataPtr.loadUnaligned(as: in_pktinfo.self).ipi_addr
            }
            #endif

            unsafe ptr = ptr.advanced(by: alignUp(cmsgLen))
        }
        return nil
    }
}
#endif

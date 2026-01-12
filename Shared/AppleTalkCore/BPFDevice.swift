import Foundation
import Darwin

final class BPFDevice {
    enum BPFError: Swift.Error {
        case noAvailableDevice
        case openFailed(Int32)
        case ioctlFailed(String, Int32)
        case readFailed(Int32)
        case writeFailed(Int32)
        case notOpen
        case kqueueFailed(Int32)
    }

    private var fd: Int32 = -1
    private var kq: Int32 = -1
    private(set) var bufferLength: Int = 0
    private(set) var interfaceName: String

    init(interfaceName: String, promiscuous: Bool = true, enableSNAPFilter: Bool = true) throws {
        self.interfaceName = interfaceName
        self.fd = try BPFDevice.openBPFDevice()
        try configureInterface(interfaceName)
        try configureImmediateMode()
        try configureHeaderComplete()
        // Use non-blocking mode with kqueue for immediate wakeup on packet arrival
        try configureNonBlocking()
        try configureKqueue()
        if enableSNAPFilter {
            try configureSNAPFilter()
        }
        if promiscuous {
            try configurePromiscuousMode()
        }
        self.bufferLength = try readBufferLength()
    }

    deinit {
        close()
    }

    func close() {
        if kq >= 0 {
            _ = Darwin.close(kq)
            kq = -1
        }
        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }

    /// Wait for packets using kqueue (immediate wakeup when data arrives)
    /// timeout in milliseconds, 0 = no wait, -1 = wait forever
    func readPackets(timeoutMs: Int = 1) throws -> [BPFPacket] {
        guard fd >= 0 else { throw BPFError.notOpen }

        // Wait for data using kqueue (much more efficient than polling)
        if kq >= 0 {
            var event = kevent()
            var timeout = timespec(tv_sec: timeoutMs / 1000, tv_nsec: (timeoutMs % 1000) * 1_000_000)

            let nEvents: Int32
            if timeoutMs >= 0 {
                nEvents = kevent(kq, nil, 0, &event, 1, &timeout)
            } else {
                nEvents = kevent(kq, nil, 0, &event, 1, nil)
            }

            if nEvents < 0 {
                if errno == EINTR { return [] }
                throw BPFError.kqueueFailed(errno)
            }
            if nEvents == 0 {
                return []  // Timeout, no data
            }
        }

        // Read available data
        var buffer = [UInt8](repeating: 0, count: bufferLength)
        let bufferCount = buffer.count
        let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return Darwin.read(fd, baseAddress, bufferCount)
        }
        if bytesRead < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return []  // No data available (non-blocking)
            }
            throw BPFError.readFailed(errno)
        }
        if bytesRead == 0 {
            return []
        }
        return parsePackets(from: buffer, bytesRead: bytesRead)
    }

    func writeFrame(_ frame: Data) throws {
        guard fd >= 0 else { throw BPFError.notOpen }
        let written = frame.withUnsafeBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return Darwin.write(fd, baseAddress, frame.count)
        }
        if written < 0 {
            throw BPFError.writeFailed(errno)
        }
    }

    private func configureInterface(_ name: String) throws {
        var ifr = ifreq()
        let nameBytes = Array(name.utf8)
        withUnsafeMutableBytes(of: &ifr.ifr_name) { rawBuffer in
            rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            nameBytes.withUnsafeBytes { srcBuffer in
                let count = min(nameBytes.count, rawBuffer.count - 1)
                rawBuffer.copyBytes(from: srcBuffer.prefix(count))
            }
        }
        if ioctl(fd, BIOCSETIF, &ifr) < 0 {
            throw BPFError.ioctlFailed("BIOCSETIF", errno)
        }
    }

    private func configureImmediateMode() throws {
        var immediate: UInt32 = 1
        if ioctl(fd, BIOCIMMEDIATE, &immediate) < 0 {
            throw BPFError.ioctlFailed("BIOCIMMEDIATE", errno)
        }
    }

    private func configureReadTimeout(seconds: Int32, microseconds: Int32) throws {
        var timeout = timeval(tv_sec: __darwin_time_t(seconds), tv_usec: microseconds)
        if ioctl(fd, BIOCSRTIMEOUT, &timeout) < 0 {
            if errno != EINVAL {
                throw BPFError.ioctlFailed("BIOCSRTIMEOUT", errno)
            }
        }
    }

    private func configureHeaderComplete() throws {
        var complete: UInt32 = 1
        if ioctl(fd, BIOCSHDRCMPLT, &complete) < 0 {
            throw BPFError.ioctlFailed("BIOCSHDRCMPLT", errno)
        }
    }

    private func configureNonBlocking() throws {
        let flags = fcntl(fd, F_GETFL)
        if flags < 0 {
            throw BPFError.ioctlFailed("F_GETFL", errno)
        }
        if fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 {
            throw BPFError.ioctlFailed("F_SETFL", errno)
        }
    }

    private func configureKqueue() throws {
        kq = kqueue()
        if kq < 0 {
            throw BPFError.kqueueFailed(errno)
        }
        // Register BPF fd for read events
        var change = kevent(
            ident: UInt(fd),
            filter: Int16(EVFILT_READ),
            flags: UInt16(EV_ADD | EV_ENABLE),
            fflags: 0,
            data: 0,
            udata: nil
        )
        if kevent(kq, &change, 1, nil, 0, nil) < 0 {
            Darwin.close(kq)
            kq = -1
            throw BPFError.kqueueFailed(errno)
        }
    }

    private func configurePromiscuousMode() throws {
        if ioctl(fd, BIOCPROMISC, 0) < 0 {
            if errno != EINVAL {
                throw BPFError.ioctlFailed("BIOCPROMISC", errno)
            }
        }
    }

    private func configureSNAPFilter() throws {
        var instructions = [
            bpf_insn(code: UInt16(BPF_LD + BPF_H + BPF_ABS), jt: 0, jf: 0, k: 12),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 7, jf: 0, k: 0x809B),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 6, jf: 0, k: 0x80F3),
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 14),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 5, k: 0xAA),
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 15),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 3, k: 0xAA),
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 16),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 1, k: 0x03),
            bpf_insn(code: UInt16(BPF_RET + BPF_K), jt: 0, jf: 0, k: UInt32.max),
            bpf_insn(code: UInt16(BPF_RET + BPF_K), jt: 0, jf: 0, k: 0)
        ]
        let instructionCount = instructions.count
        try instructions.withUnsafeMutableBufferPointer { buffer in
            var program = bpf_program(bf_len: UInt32(instructionCount), bf_insns: buffer.baseAddress)
            if ioctl(fd, BIOCSETF, &program) < 0 {
                if errno != EINVAL {
                    throw BPFError.ioctlFailed("BIOCSETF", errno)
                }
            }
        }
    }

    private func readBufferLength() throws -> Int {
        var length: UInt32 = 0
        if ioctl(fd, BIOCGBLEN, &length) < 0 {
            throw BPFError.ioctlFailed("BIOCGBLEN", errno)
        }
        return Int(length)
    }

    private func parsePackets(from buffer: [UInt8], bytesRead: Int) -> [BPFPacket] {
        var packets: [BPFPacket] = []
        var offset = 0
        while offset < bytesRead {
            let header = buffer.withUnsafeBytes { rawBuffer -> bpf_hdr? in
                guard let baseAddress = rawBuffer.baseAddress else { return nil }
                let headerPtr = baseAddress.advanced(by: offset).assumingMemoryBound(to: bpf_hdr.self)
                return headerPtr.pointee
            }
            guard let bpfHeader = header else { break }
            let headerLength = Int(bpfHeader.bh_hdrlen)
            let capturedLength = Int(bpfHeader.bh_caplen)
            let packetStart = offset + headerLength
            let packetEnd = packetStart + capturedLength
            if packetEnd > bytesRead {
                break
            }
            let packetData = Data(buffer[packetStart..<packetEnd])
            let seconds = Double(bpfHeader.bh_tstamp.tv_sec)
            let usec = Double(bpfHeader.bh_tstamp.tv_usec)
            packets.append(BPFPacket(data: packetData, timestamp: seconds + usec / 1_000_000))
            offset += bpfWordAlign(headerLength + capturedLength)
        }
        return packets
    }

    private static func openBPFDevice() throws -> Int32 {
        for index in 0..<255 {
            let path = "/dev/bpf\(index)"
            let fd = Darwin.open(path, O_RDWR)
            if fd >= 0 {
                return fd
            }
            if errno == EBUSY {
                continue
            }
        }
        throw BPFError.noAvailableDevice
    }
}

struct BPFPacket {
    let data: Data
    let timestamp: Double
}

private let bpfAlignment = MemoryLayout<UInt32>.alignment

private func bpfWordAlign(_ length: Int) -> Int {
    (length + (bpfAlignment - 1)) & ~(bpfAlignment - 1)
}

private let IOC_IN: UInt = 0x80000000
private let IOC_OUT: UInt = 0x40000000
private let IOC_INOUT: UInt = IOC_IN | IOC_OUT
private let IOCPARM_MASK: UInt = 0x1FFF

private func IOC(_ inoutFlag: UInt, _ group: UInt8, _ num: UInt8, _ length: UInt) -> UInt {
    inoutFlag | ((length & IOCPARM_MASK) << 16) | (UInt(group) << 8) | UInt(num)
}

private func IOW(_ group: UInt8, _ num: UInt8, _ length: UInt) -> UInt {
    IOC(IOC_IN, group, num, length)
}

private func IOR(_ group: UInt8, _ num: UInt8, _ length: UInt) -> UInt {
    IOC(IOC_OUT, group, num, length)
}

private func IO(_ group: UInt8, _ num: UInt8) -> UInt {
    IOC(0, group, num, 0)
}

private let BIOCSETIF: UInt = IOW(0x42, 108, UInt(MemoryLayout<ifreq>.size))
private let BIOCSRTIMEOUT: UInt = IOW(0x42, 109, UInt(MemoryLayout<timeval>.size))
private let BIOCIMMEDIATE: UInt = IOW(0x42, 112, UInt(MemoryLayout<UInt32>.size))
private let BIOCSHDRCMPLT: UInt = IOW(0x42, 117, UInt(MemoryLayout<UInt32>.size))
private let BIOCPROMISC: UInt = IO(0x42, 105)
private let BIOCSETF: UInt = IOW(0x42, 103, UInt(MemoryLayout<bpf_program>.size))
private let BIOCGBLEN: UInt = IOR(0x42, 102, UInt(MemoryLayout<UInt32>.size))

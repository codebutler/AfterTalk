#if os(macOS)
import Foundation
import Darwin

/// Berkeley Packet Filter device for raw Ethernet I/O on macOS.
/// Conforms to RawEthernetIO for use with NIO.
public final class BPFDevice: RawEthernetIO, @unchecked Sendable {
    public enum BPFError: Swift.Error {
        case noAvailableDevice
        case openFailed(Int32)
        case ioctlFailed(String, Int32)
        case readFailed(Int32)
        case writeFailed(Int32)
        case notOpen
    }

    private var fd: Int32 = -1
    private(set) var bufferLength: Int = 0
    private(set) var interfaceName: String

    // MARK: - RawEthernetIO

    public var fileDescriptor: Int32 { fd }

    public init(interfaceName: String, promiscuous: Bool = true, enableSNAPFilter: Bool = true) throws {
        self.interfaceName = interfaceName
        self.fd = try BPFDevice.openBPFDevice()
        try configureInterface(interfaceName)
        try configureImmediateMode()
        try configureHeaderComplete()
        try configureNonBlocking()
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

    public func close() {
        if fd >= 0 {
            _ = Darwin.close(fd)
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
        guard fd >= 0 else { throw BPFError.notOpen }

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

        return parseFrames(from: buffer, bytesRead: bytesRead)
    }

    /// Read packets with timestamps (for backward compatibility)
    public func readPackets() throws -> [BPFPacket] {
        guard fd >= 0 else { throw BPFError.notOpen }

        var buffer = [UInt8](repeating: 0, count: bufferLength)
        let bufferCount = buffer.count
        let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return Darwin.read(fd, baseAddress, bufferCount)
        }

        if bytesRead < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                return []
            }
            throw BPFError.readFailed(errno)
        }
        if bytesRead == 0 {
            return []
        }

        return parsePackets(from: buffer, bytesRead: bytesRead)
    }

    public func writeFrame(_ frame: Data) throws {
        guard fd >= 0 else { throw BPFError.notOpen }
        let written = frame.withUnsafeBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return Darwin.write(fd, baseAddress, frame.count)
        }
        if written < 0 {
            throw BPFError.writeFailed(errno)
        }
    }

    // MARK: - Configuration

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

    // MARK: - Parsing

    private func parseFrames(from buffer: [UInt8], bytesRead: Int) -> [Data] {
        var frames: [Data] = []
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
            frames.append(Data(buffer[packetStart..<packetEnd]))
            offset += bpfWordAlign(headerLength + capturedLength)
        }
        return frames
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

// MARK: - Supporting Types

public struct BPFPacket: Sendable {
    public let data: Data
    public let timestamp: Double

    public init(data: Data, timestamp: Double) {
        self.data = data
        self.timestamp = timestamp
    }
}

private let bpfAlignment = MemoryLayout<UInt32>.alignment

private func bpfWordAlign(_ length: Int) -> Int {
    (length + (bpfAlignment - 1)) & ~(bpfAlignment - 1)
}

// MARK: - ioctl Constants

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
#endif

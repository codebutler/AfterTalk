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
    }

    private var fd: Int32 = -1
    private(set) var bufferLength: Int = 0
    private(set) var interfaceName: String

    init(interfaceName: String, promiscuous: Bool = true) throws {
        self.interfaceName = interfaceName
        self.fd = try BPFDevice.openBPFDevice()
        try configureInterface(interfaceName)
        try configureImmediateMode()
        try configureHeaderComplete()
        try configureSNAPFilter()
        if promiscuous {
            try configurePromiscuousMode()
        }
        self.bufferLength = try readBufferLength()
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            _ = Darwin.close(fd)
            fd = -1
        }
    }

    func readPackets() throws -> [BPFPacket] {
        guard fd >= 0 else { throw BPFError.notOpen }
        var buffer = [UInt8](repeating: 0, count: bufferLength)
        let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return -1 }
            return Darwin.read(fd, baseAddress, buffer.count)
        }
        if bytesRead < 0 {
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
            _ = nameBytes.withUnsafeBytes { srcBuffer in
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

    private func configurePromiscuousMode() throws {
        if ioctl(fd, BIOCPROMISC, nil) < 0 {
            throw BPFError.ioctlFailed("BIOCPROMISC", errno)
        }
    }

    private func configureSNAPFilter() throws {
        var instructions = [
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 14),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 6, k: 0xAA),
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 15),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 4, k: 0xAA),
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 16),
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 2, k: 0x03),
            bpf_insn(code: UInt16(BPF_RET + BPF_K), jt: 0, jf: 0, k: UInt32.max),
            bpf_insn(code: UInt16(BPF_RET + BPF_K), jt: 0, jf: 0, k: 0)
        ]
        var program = bpf_program(bf_len: UInt32(instructions.count), bf_insns: &instructions)
        if ioctl(fd, BIOCSETF, &program) < 0 {
            throw BPFError.ioctlFailed("BIOCSETF", errno)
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
            packets.append(BPFPacket(data: packetData, timestamp: bpfHeader.bh_tstamp))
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
    let timestamp: timeval
}

private let bpfAlignment = MemoryLayout<UInt32>.alignment

private func bpfWordAlign(_ length: Int) -> Int {
    (length + (bpfAlignment - 1)) & ~(bpfAlignment - 1)
}

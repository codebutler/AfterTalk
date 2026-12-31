#if os(macOS)
public import Foundation
import Darwin
import NIOConcurrencyHelpers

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

    private let lock = NIOLock()
    private var fd: Int32 = -1
    /// Owns and closes the device.
    private let readWaiter: DescriptorReadWaiter
    private var pendingFrames: [Data] = []
    private(set) var bufferLength: Int = 0
    private(set) var interfaceName: String

    // MARK: - RawEthernetIO

    public var fileDescriptor: Int32 {
        lock.withLock { fd }
    }

    public init(interfaceName: String, promiscuous: Bool = true, enableSNAPFilter: Bool = true) throws {
        self.interfaceName = interfaceName
        let opened = try BPFDevice.openBPFDevice()
        self.fd = opened
        self.readWaiter = DescriptorReadWaiter(descriptor: opened, label: "com.codebutler.aftertalk.bpf.wait")
        do {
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
    /// Buffers any extra frames returned in the same BPF read so none are silently dropped.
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

    /// Read all available frames (non-blocking). Returns empty array if no data.
    public func readFrames() throws -> [Data] {
        let (currentFD, buffered) = lock.withLock { () -> (Int32, [Data]) in
            let drained = pendingFrames
            pendingFrames.removeAll()
            return (fd, drained)
        }
        guard currentFD >= 0 else { throw BPFError.notOpen }

        var buffer = [UInt8](repeating: 0, count: bufferLength)
        let bufferCount = buffer.count
        var bytesRead = -1
        while true {
            bytesRead = unsafe withMutableByteBuffer(&buffer) { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                return unsafe Darwin.read(currentFD, baseAddress, bufferCount)
            }
            if bytesRead < 0 && errno == EINTR { continue }
            break
        }

        if bytesRead < 0 {
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK {
                return buffered  // No additional data available (non-blocking)
            }
            if !buffered.isEmpty {
                return buffered
            }
            throw BPFError.readFailed(err)
        }
        if bytesRead == 0 {
            return buffered
        }

        let parsed = parseFrames(from: buffer, bytesRead: bytesRead)
        return buffered.isEmpty ? parsed : buffered + parsed
    }

    /// Read packets with timestamps (for backward compatibility)
    public func readPackets() throws -> [BPFPacket] {
        let currentFD = lock.withLock { fd }
        guard currentFD >= 0 else { throw BPFError.notOpen }

        var buffer = [UInt8](repeating: 0, count: bufferLength)
        let bufferCount = buffer.count
        var bytesRead = -1
        while true {
            bytesRead = unsafe withMutableByteBuffer(&buffer) { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                return unsafe Darwin.read(currentFD, baseAddress, bufferCount)
            }
            if bytesRead < 0 && errno == EINTR { continue }
            break
        }

        if bytesRead < 0 {
            let err = errno
            if err == EAGAIN || err == EWOULDBLOCK {
                return []
            }
            throw BPFError.readFailed(err)
        }
        if bytesRead == 0 {
            return []
        }

        return parsePackets(from: buffer, bytesRead: bytesRead)
    }

    public func writeFrame(_ frame: Data) throws {
        guard !frame.isEmpty else { return }
        let currentFD = lock.withLock { fd }
        guard currentFD >= 0 else { throw BPFError.notOpen }
        while true {
            let written = unsafe frame.withUnsafeBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                return unsafe Darwin.write(currentFD, baseAddress, frame.count)
            }
            if written >= 0 { return }
            let err = errno
            if err == EINTR { continue }
            // Transient ENOBUFS/EAGAIN on O_NONBLOCK BPF device behaves like Ethernet drop.
            if err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS { return }
            throw BPFError.writeFailed(err)
        }
    }

    // MARK: - Configuration

    private func configureInterface(_ name: String) throws {
        var ifr = unsafe ifreq()
        let nameBytes = Array(name.utf8)
        unsafe withUnsafeMutableBytes(of: &ifr.ifr_name) { rawBuffer in
            _ = unsafe rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            unsafe withByteBufferCompat(nameBytes) { srcBuffer in
                let count = min(nameBytes.count, rawBuffer.count - 1)
                unsafe rawBuffer.copyBytes(from: srcBuffer.prefix(count))
            }
        }
        if unsafe ioctl(fd, BIOCSETIF, &ifr) < 0 {
            throw BPFError.ioctlFailed("BIOCSETIF", errno)
        }
    }

    private func configureImmediateMode() throws {
        var immediate: UInt32 = 1
        if unsafe ioctl(fd, BIOCIMMEDIATE, &immediate) < 0 {
            throw BPFError.ioctlFailed("BIOCIMMEDIATE", errno)
        }
    }

    private func configureHeaderComplete() throws {
        var complete: UInt32 = 1
        if unsafe ioctl(fd, BIOCSHDRCMPLT, &complete) < 0 {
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
        // Accept:
        // 1. Ethernet II AppleTalk (0x809B) or AARP (0x80F3)
        // 2. IEEE 802.3 (length <= 1500) + LLC/SNAP (AA:AA:03) with AppleTalk OUI/PID (08:00:07 + 809B)
        //    or AARP OUI/PID (00:00:00 + 80F3)
        var instructions = [
            // 0: load EtherType/Length at [12..13]
            bpf_insn(code: UInt16(BPF_LD + BPF_H + BPF_ABS), jt: 0, jf: 0, k: 12),
            // 1: Ethernet II AppleTalk -> accept (17): delta = 17 - 2 = 15
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 15, jf: 0, k: 0x809B),
            // 2: Ethernet II AARP -> accept (17): delta = 17 - 3 = 14
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 14, jf: 0, k: 0x80F3),
            // 3: must be 802.3 length <= 1500; if > 1500 -> drop (18): delta = 18 - 4 = 14
            bpf_insn(code: UInt16(BPF_JMP + BPF_JGT + BPF_K), jt: 14, jf: 0, k: 1500),
            // 4: load DSAP [14]
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 14),
            // 5: != 0xAA -> drop (18): delta = 18 - 6 = 12
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 12, k: 0xAA),
            // 6: load SSAP [15]
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 15),
            // 7: != 0xAA -> drop (18): delta = 18 - 8 = 10
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 10, k: 0xAA),
            // 8: load Control [16]
            bpf_insn(code: UInt16(BPF_LD + BPF_B + BPF_ABS), jt: 0, jf: 0, k: 16),
            // 9: != 0x03 -> drop (18): delta = 18 - 10 = 8
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 8, k: 0x03),
            // 10: load PID [20..21]
            bpf_insn(code: UInt16(BPF_LD + BPF_H + BPF_ABS), jt: 0, jf: 0, k: 20),
            // 11: PID == 0x809B -> 13 (delta=1), else -> 12 (delta=0)
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 1, jf: 0, k: 0x809B),
            // 12: PID == 0x80F3 -> 15 (delta=2), else -> drop (18, delta=5)
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 2, jf: 5, k: 0x80F3),
            // 13: load [16..19] (Control + OUI) for AppleTalk
            bpf_insn(code: UInt16(BPF_LD + BPF_W + BPF_ABS), jt: 0, jf: 0, k: 16),
            // 14: == 0x03080007 -> accept (17, delta=2), else -> drop (18, delta=3)
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 2, jf: 3, k: 0x03080007),
            // 15: load [16..19] (Control + OUI) for AARP
            bpf_insn(code: UInt16(BPF_LD + BPF_W + BPF_ABS), jt: 0, jf: 0, k: 16),
            // 16: == 0x03000000 -> accept (17, delta=0), else -> drop (18, delta=1)
            bpf_insn(code: UInt16(BPF_JMP + BPF_JEQ + BPF_K), jt: 0, jf: 1, k: 0x03000000),
            // 17: accept
            bpf_insn(code: UInt16(BPF_RET + BPF_K), jt: 0, jf: 0, k: UInt32.max),
            // 18: drop
            bpf_insn(code: UInt16(BPF_RET + BPF_K), jt: 0, jf: 0, k: 0)
        ]
        let instructionCount = instructions.count
        try unsafe withMutableBufferPointerCompat(&instructions) { buffer in
            var program = unsafe bpf_program(bf_len: UInt32(instructionCount), bf_insns: buffer.baseAddress)
            if unsafe ioctl(fd, BIOCSETF, &program) < 0 {
                if errno != EINVAL {
                    throw BPFError.ioctlFailed("BIOCSETF", errno)
                }
            }
        }
    }

    private func readBufferLength() throws -> Int {
        var length: UInt32 = 0
        if unsafe ioctl(fd, BIOCGBLEN, &length) < 0 {
            throw BPFError.ioctlFailed("BIOCGBLEN", errno)
        }
        return Int(length)
    }

    // MARK: - Parsing

    private static let minimumBPFHeaderSize =
        (MemoryLayout<bpf_hdr>.offset(of: \.bh_hdrlen) ?? 16) + MemoryLayout<UInt16>.size

    private func parseFrames(from buffer: [UInt8], bytesRead: Int) -> [Data] {
        var frames: [Data] = []
        let bpfStructSize = MemoryLayout<bpf_hdr>.size
        let safeLimit = min(bytesRead, buffer.count)
        var offset = 0
        while offset + bpfStructSize <= safeLimit {
            let bpfHeader = unsafe withByteBufferCompat(buffer) { rawBuffer in
                unsafe rawBuffer.loadUnaligned(fromByteOffset: offset, as: bpf_hdr.self)
            }
            let headerLength = Int(bpfHeader.bh_hdrlen)
            let capturedLength = Int(bpfHeader.bh_caplen)
            // On macOS, bh_hdrlen is SIZEOF_BPF_HDR (18 bytes, unpadded) so the
            // 14-byte Ethernet header lands the payload on a 4-byte boundary, while
            // MemoryLayout<bpf_hdr>.size is 20 due to struct tail padding.
            guard headerLength >= Self.minimumBPFHeaderSize, capturedLength >= 0 else { break }
            let (packetStart, startOverflow) = offset.addingReportingOverflow(headerLength)
            guard !startOverflow else { break }
            let (packetEnd, endOverflow) = packetStart.addingReportingOverflow(capturedLength)
            guard !endOverflow, packetEnd <= safeLimit else { break }
            frames.append(Data(buffer[packetStart..<packetEnd]))
            let step = bpfWordAlign(headerLength + capturedLength)
            guard step > 0 else { break }
            offset += step
        }
        return frames
    }

    private func parsePackets(from buffer: [UInt8], bytesRead: Int) -> [BPFPacket] {
        var packets: [BPFPacket] = []
        let bpfStructSize = MemoryLayout<bpf_hdr>.size
        let safeLimit = min(bytesRead, buffer.count)
        var offset = 0
        while offset + bpfStructSize <= safeLimit {
            let bpfHeader = unsafe withByteBufferCompat(buffer) { rawBuffer in
                unsafe rawBuffer.loadUnaligned(fromByteOffset: offset, as: bpf_hdr.self)
            }
            let headerLength = Int(bpfHeader.bh_hdrlen)
            let capturedLength = Int(bpfHeader.bh_caplen)
            guard headerLength >= Self.minimumBPFHeaderSize, capturedLength >= 0 else { break }
            let (packetStart, startOverflow) = offset.addingReportingOverflow(headerLength)
            guard !startOverflow else { break }
            let (packetEnd, endOverflow) = packetStart.addingReportingOverflow(capturedLength)
            guard !endOverflow, packetEnd <= safeLimit else { break }
            let packetData = Data(buffer[packetStart..<packetEnd])
            let seconds = Double(bpfHeader.bh_tstamp.tv_sec)
            let usec = Double(bpfHeader.bh_tstamp.tv_usec)
            packets.append(BPFPacket(data: packetData, timestamp: seconds + usec / 1_000_000))
            let step = bpfWordAlign(headerLength + capturedLength)
            guard step > 0 else { break }
            offset += step
        }
        return packets
    }

    private static func openBPFDevice() throws -> Int32 {
        for index in 0...255 {
            let path = "/dev/bpf\(index)"
            let fd = unsafe Darwin.open(path, O_RDWR)
            if fd >= 0 {
                return fd
            }
            let err = errno
            if err == EBUSY {
                continue
            }
            if err == EACCES || err == EPERM {
                throw BPFError.openFailed(err)
            }
            if err == ENOENT {
                break
            }
        }
        throw BPFError.noAvailableDevice
    }
}

// MARK: - Supporting Types

/// One frame read from a packet capture device, with the time it arrived.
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

private let IOC_VOID: UInt = 0x20000000
private let IOC_OUT: UInt = 0x40000000
private let IOC_IN: UInt = 0x80000000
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
    IOC(IOC_VOID, group, num, 0)
}

private let BIOCSETIF: UInt = IOW(0x42, 108, UInt(unsafe MemoryLayout<ifreq>.size))
private let BIOCIMMEDIATE: UInt = IOW(0x42, 112, UInt(MemoryLayout<UInt32>.size))
private let BIOCSHDRCMPLT: UInt = IOW(0x42, 117, UInt(MemoryLayout<UInt32>.size))
private let BIOCPROMISC: UInt = IO(0x42, 105)
private let BIOCSETF: UInt = IOW(0x42, 103, UInt(unsafe MemoryLayout<bpf_program>.size))
private let BIOCGBLEN: UInt = IOR(0x42, 102, UInt(MemoryLayout<UInt32>.size))
#endif

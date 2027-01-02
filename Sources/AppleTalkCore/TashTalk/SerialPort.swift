// SerialPort.swift
// AppleTalkCore
//
// Cross-platform POSIX serial port abstraction & USB serial device discovery.
// Designed for TashTalk (1,000,000 baud, 8N1, RTS/CTS) and reusable for future
// serial protocols (e.g. ARAP).
//
// Platform specifics:
//   - macOS: `termios` raw 8N1 + `CRTSCTS` + `IOSSIOSPEED` ioctl for 1 Mbps;
//            discovers `/dev/cu.usbserial-*` and `/dev/cu.usbmodem*`.
//   - Linux: `termios` raw 8N1 + `CRTSCTS` + `B1000000` (with standard baud table);
//            discovers `/dev/ttyUSB*` and `/dev/ttyACM*`.
//   - WASI:  Protocol & value types compile cleanly; `SerialPortDiscovery` returns `[]`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
#endif
import Utilities

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - WASI-Safe Value Types & Stream Protocol

/// Discovered USB or platform serial port device.
public struct SerialPortDevice: Identifiable, Equatable, Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Equatable, Hashable, Sendable {
        case usbSerial
        case usbModem
        case other
    }

    public var id: String { path }
    public let path: String
    public let name: String
    public let kind: Kind

    public init(path: String, name: String? = nil, kind: Kind = .usbSerial) {
        self.path = path
        self.name = name ?? TashTalkConstants.shortDeviceName(for: path)
        self.kind = kind
    }

    /// Friendly label for menus and pickers (e.g. `"USB Serial — cu.usbserial-FT1234"`).
    public var displayLabel: String {
        switch kind {
        case .usbSerial:
            return "USB Serial — \(name)"
        case .usbModem:
            return "USB Modem — \(name)"
        case .other:
            return name
        }
    }
}

/// Serial port configuration parameters (8N1 raw framing).
public struct SerialPortConfiguration: Equatable, Hashable, Sendable {
    public let baudRate: UInt32
    public let hardwareFlowControl: Bool
    /// How long the device may take no data at all before a write fails and the port is closed. `nil` waits forever.
    public let writeStallLimit: Duration?

    public init(
        baudRate: UInt32 = TashTalkConstants.defaultBaudRate,
        hardwareFlowControl: Bool = true,
        writeStallLimit: Duration? = nil
    ) {
        self.baudRate = baudRate
        self.hardwareFlowControl = hardwareFlowControl
        self.writeStallLimit = writeStallLimit
    }

    /// Standard TashTalk configuration: 1,000,000 baud, 8N1, RTS/CTS hardware flow control.
    ///
    /// The adapter holds CTS off while its 128-byte queue is half full (`protocol.md`, "Flow Control"), which
    /// lasts as long as the frames before take on the cable. The longest one, of 603 bytes, takes about 21 ms at
    /// 230.4 kbit/s (*Inside AppleTalk, 2nd Ed.*, Ch. 1). An adapter that takes nothing for two seconds hangs or
    /// is no TashTalk.
    public static let tashTalk = SerialPortConfiguration(
        baudRate: TashTalkConstants.defaultBaudRate,
        hardwareFlowControl: true,
        writeStallLimit: .seconds(2)
    )

    /// Standard async serial configuration for ARAP (AppleTalk Remote Access Protocol)
    /// dial-in links: 8N1 raw framing at standard modem/serial speeds (default 57,600 baud).
    ///
    /// A Mac that was switched off holds CTS off for good, and then the call has to end. A busy one may do so for
    /// some seconds. Calls over TCP have the same limit.
    public static func arap(
        baudRate: UInt32 = 57_600,
        hardwareFlowControl: Bool = true
    ) -> SerialPortConfiguration {
        SerialPortConfiguration(
            baudRate: baudRate,
            hardwareFlowControl: hardwareFlowControl,
            writeStallLimit: .seconds(60)
        )
    }
}

/// Errors from opening, configuring, reading, or writing a serial port.
public enum SerialPortError: Error, LocalizedError, Equatable, Sendable {
    case emptyDevicePath
    case noDevice
    case severalDevices([String])
    case openFailed(path: String, errno: Int32, message: String)
    case configurationFailed(operation: String, errno: Int32, message: String)
    case unsupportedBaudRate(UInt32)
    case writeFailed(errno: Int32, message: String)
    case notOpen
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .emptyDevicePath:
            return "No serial device path specified."
        case .noDevice:
            return "No USB serial adapter is connected."
        case .severalDevices(let paths):
            return "Several USB serial adapters are connected. Choose one of them: \(paths.joined(separator: ", "))"
        case .openFailed(let path, let code, let message):
            return "Failed to open serial port '\(path)' (errno \(code): \(message))"
        case .configurationFailed(let op, let code, let message):
            return "Serial port \(op) failed (errno \(code): \(message))"
        case .unsupportedBaudRate(let rate):
            return "Unsupported serial baud rate: \(rate)"
        case .writeFailed(let code, let message):
            return "Serial port write failed (errno \(code): \(message))"
        case .notOpen:
            return "Serial port is not open."
        case .unsupportedPlatform:
            return "POSIX serial ports are not supported on this platform."
        }
    }
}

/// Asynchronous bidirectional byte-stream interface for serial hardware and in-memory mocks.
public protocol SerialByteStream: Sendable {
    /// Human-readable device identifier (e.g. `"/dev/cu.usbserial-FT1234"` or `"virtual://..."`).
    var deviceDescription: String { get }

    /// Open and configure the serial port.
    func open() async throws

    /// Write raw bytes to the serial port, honoring hardware flow control backpressure.
    func write(_ data: Data) async throws

    /// Stream of raw byte chunks read from the serial port until closed.
    func incomingBytes() async -> AsyncStream<Data>

    /// Close the serial port and finish any active incoming byte streams.
    func close() async
}

// MARK: - USB Serial Device Discovery

/// Discovers locally attached USB serial devices suitable for TashTalk.
public enum SerialPortDiscovery {
    /// Scan `/dev` for USB serial adapters.
    /// - macOS: `/dev/cu.usbserial-*`, `/dev/cu.usbmodem*`
    /// - Linux: `/dev/ttyUSB*`, `/dev/ttyACM*`
    /// - WASI:  always returns `[]`
    public static func availableDevices() -> [SerialPortDevice] {
        #if os(WASI)
        return []
        #else
        return scanDirectory(at: "/dev")
        #endif
    }

    /// The device that `auto` stands for. TashTalk firmware can't identify itself, so with several there is no telling.
    ///
    /// - Parameter others: Paths of other devices, which don't count. A path is dropped once its device is gone,
    ///   because the system may give it to the next one.
    static func onlyDevice(among all: [SerialPortDevice], besides others: inout Set<String>) throws -> SerialPortDevice {
        others.formIntersection(all.map(\.path))
        let devices = all.filter { !others.contains($0.path) }
        guard let device = devices.first else { throw SerialPortError.noDevice }
        guard devices.count == 1 else { throw SerialPortError.severalDevices(devices.map(\.path)) }
        return device
    }

    #if !os(WASI)
    /// Scan an arbitrary directory (exposed as internal for deterministic unit testing).
    static func scanDirectory(at directoryPath: String) -> [SerialPortDevice] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directoryPath) else {
            return []
        }

        let base = directoryPath.hasSuffix("/") ? String(directoryPath.dropLast()) : directoryPath
        var devices: [SerialPortDevice] = []

        for entry in entries {
            #if os(macOS)
            if entry.hasPrefix("cu.usbserial") {
                devices.append(SerialPortDevice(path: "\(base)/\(entry)", name: entry, kind: .usbSerial))
            } else if entry.hasPrefix("cu.usbmodem") {
                devices.append(SerialPortDevice(path: "\(base)/\(entry)", name: entry, kind: .usbModem))
            }
            #elseif os(Linux)
            if entry.hasPrefix("ttyUSB") {
                devices.append(SerialPortDevice(path: "\(base)/\(entry)", name: entry, kind: .usbSerial))
            } else if entry.hasPrefix("ttyACM") {
                devices.append(SerialPortDevice(path: "\(base)/\(entry)", name: entry, kind: .usbModem))
            }
            #endif
        }

        // Prefer USB serial adapters (FTDI/CH340/CP210x) before USB CDC modems, then alphabetical.
        devices.sort { a, b in
            if a.kind != b.kind {
                return a.kind == .usbSerial
            }
            return a.path < b.path
        }
        return devices
    }
    #endif
}

// MARK: - POSIX Serial Port Implementation (macOS & Linux)

#if !os(WASI)

/// A serial port on macOS and Linux, with RTS/CTS flow control.
///
/// It uses `termios`. Speeds above the standard ones need `IOSSIOSPEED` on macOS and `B1000000` on Linux. A
/// `DispatchSourceRead` reports received bytes without polling.
public final class POSIXSerialPort: SerialByteStream, Sendable {
    public let path: String
    public let configuration: SerialPortConfiguration
    public var deviceDescription: String { path }

    private struct State {
        var fd: Int32 = -1
        var readSource: SourceBox<any DispatchSourceRead>?
        var streamContinuation: AsyncStream<Data>.Continuation?
        var incomingStream: AsyncStream<Data>?
        /// Descriptors that are open, including one that is still being closed on the queues.
        var openDescriptors = 0
        var closeWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
        var nextCloseWaiter: UInt64 = 0
    }

    private let state = Locked(State())
    private let ioQueue: DispatchQueue
    /// Dedicated serial TX queue separate from `ioQueue` (`DispatchSourceRead`) so CTS
    /// backpressure inside `writeAllBlockingWithPoll` never starves inbound RX reads or EOF.
    private let txQueue: DispatchQueue

    /// macOS `IOSSIOSPEED` ioctl request code (`_IOW('T', 2, speed_t)` from `<IOKit/serial/ioss.h>`).
    #if os(macOS)
    private static let iossiospeedRequest: UInt = {
        let iocIn: UInt = 0x8000_0000
        let sizeBits = UInt(MemoryLayout<speed_t>.size & 0x1FFF) << 16
        let groupBits = UInt(0x54) << 8 // 'T'
        let numBits: UInt = 2
        return iocIn | sizeBits | groupBits | numBits
    }()

    /// macOS `TIOCEXCL` ioctl request code (`_IO('t', 13)` from `<sys/ttycom.h>`).
    private static let tiocexclRequest: UInt = 0x2000_740D
    #elseif os(Linux)
    /// Linux `TIOCEXCL` ioctl request code (`0x540C` from `<asm-generic/ioctls.h>`).
    private static let tiocexclRequest: UInt = 0x540C
    #endif

    public init(path: String, configuration: SerialPortConfiguration = .tashTalk) {
        self.path = path.trimmingWhitespace()
        self.configuration = configuration
        self.ioQueue = DispatchQueue(label: "com.codebutler.aftertalk.serial.\(self.path)", qos: .userInteractive)
        self.txQueue = DispatchQueue(label: "com.codebutler.aftertalk.serial.tx.\(self.path)", qos: .userInitiated)
    }

    deinit {
        closeSync()
    }

    public func open() async throws {
        guard !path.isEmpty else { throw SerialPortError.emptyDevicePath }

        let alreadyOpen: Bool = state.withLock { $0.fd >= 0 }
        if alreadyOpen { return }

        // Execute POSIX open(O_NONBLOCK) and termios/ioctl configuration on the dedicated
        // serial DispatchQueue so flaky USB-UART drivers never block Swift's cooperative pool.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            ioQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: SerialPortError.notOpen)
                    return
                }
                do {
                    try self.openSyncOnIOQueue()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func openSyncOnIOQueue() throws {
        let alreadyOpen: Bool = state.withLock { $0.fd >= 0 }
        if alreadyOpen { return }

        #if canImport(Darwin)
        let rawFD = unsafe Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        #else
        let rawFD = unsafe Glibc.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        #endif
        guard rawFD >= 0 else {
            let err = errno
            throw SerialPortError.openFailed(path: path, errno: err, message: errnoString(err))
        }

        do {
            try configurePort(fd: rawFD)
        } catch {
            #if canImport(Darwin)
            _ = Darwin.close(rawFD)
            #else
            _ = Glibc.close(rawFD)
            #endif
            throw error
        }

        var capturedCont: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data>(bufferingPolicy: .bufferingNewest(512)) { cont in
            capturedCont = cont
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: rawFD, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainReadableBytes()
        }
        source.setCancelHandler { [weak self] in
            #if canImport(Darwin)
            _ = Darwin.close(rawFD)
            #else
            _ = Glibc.close(rawFD)
            #endif
            self?.descriptorDidClose()
        }

        let box = SourceBox(source as any DispatchSourceRead)
        let continuation = capturedCont
        state.withLock { state in
            state.fd = rawFD
            state.openDescriptors += 1
            state.readSource = box
            state.streamContinuation = continuation
            state.incomingStream = stream
        }
        source.resume()
    }

    public func incomingBytes() async -> AsyncStream<Data> {
        state.withLock { state in
            if let existing = state.incomingStream {
                return existing
            }
            return AsyncStream { $0.finish() }
        }
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let currentFD: Int32 = state.withLock { $0.fd }
        guard currentFD >= 0 else { throw SerialPortError.notOpen }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            txQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: SerialPortError.notOpen)
                    return
                }
                do {
                    try self.writeAllBlockingWithPoll(data)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Closes the port. On return another `open(2)` can have the device.
    ///
    /// The port is opened with `TIOCEXCL`, so until the descriptor is really closed, which happens
    /// on the queues, a new `open(2)` fails with `EBUSY` (`tty_ioctl(4)`). A driver may hold up
    /// `close(2)` to send what it still has, so the wait ends after one second.
    public func close() async {
        closeSync()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter: UInt64? = state.withLock { state in
                guard state.openDescriptors > 0 else { return nil }
                state.nextCloseWaiter += 1
                state.closeWaiters[state.nextCloseWaiter] = continuation
                return state.nextCloseWaiter
            }
            guard let waiter else {
                continuation.resume()
                return
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1) { [self] in
                state.withLock { $0.closeWaiters.removeValue(forKey: waiter) }?.resume()
            }
        }
    }

    private func descriptorDidClose() {
        let waiters = state.withLock { state in
            state.openDescriptors -= 1
            guard state.openDescriptors == 0 else { return [CheckedContinuation<Void, Never>]() }
            let waiters = Array(state.closeWaiters.values)
            state.closeWaiters = [:]
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    private func closeSync() {
        let (source, cont, rawFD): (SourceBox<any DispatchSourceRead>?, AsyncStream<Data>.Continuation?, Int32) = state.withLock { state in
            let s = state.readSource
            let c = state.streamContinuation
            let f = state.fd
            state.readSource = nil
            state.streamContinuation = nil
            state.incomingStream = nil
            state.fd = -1
            return (s, c, f)
        }
        cont?.finish()
        // Dispatch source cancellation (which calls `close(rawFD)` in `setCancelHandler`) is
        // serialized after any active `writeAllBlockingWithPoll` on `txQueue` finishes its
        // <=200ms poll cycle and observes `fd == -1`, preventing FD-reuse races.
        if let source {
            txQueue.async {
                source.value.cancel()
            }
        } else if rawFD >= 0 {
            txQueue.async {
                #if canImport(Darwin)
                _ = Darwin.close(rawFD)
                #else
                _ = Glibc.close(rawFD)
                #endif
            }
        }
    }

    /// Configure the opened serial file descriptor for raw 8N1 operation, hardware RTS/CTS
    /// flow control, non-blocking reads, and the requested baud rate.
    ///
    /// References:
    /// - POSIX `termios(3)` (`cfmakeraw`, `CLOCAL | CREAD | CS8`, `CRTSCTS`, `VMIN=0, VTIME=0`)
    /// - Darwin `<IOKit/serial/ioss.h>` (`IOSSIOSPEED` required after `tcsetattr` for 1 Mbps)
    /// - Linux `<bits/termios-baud.h>` (`B1000000`) & `<asm-generic/ioctls.h>` (`TIOCEXCL`)
    /// - `lampmerchant/tashtalk/documentation/protocol.md` ("Flow Control": CTS deasserted at
    ///   half-full 128-byte PIC RX queue; software XON/XOFF would corrupt binary frames).
    private func configurePort(fd: Int32) throws {
        // Request exclusive tty access so another daemon (e.g. tashtalkd) cannot collide.
        // Ignore errors for pseudo-terminals used in tests.
        #if canImport(Darwin)
        _ = ioctl(fd, Self.tiocexclRequest)
        #elseif os(Linux)
        var unused: Int32 = 0
        _ = unsafe ioctl(fd, Self.tiocexclRequest, &unused)
        #endif

        var tio = termios()
        guard unsafe tcgetattr(fd, &tio) == 0 else {
            let err = errno
            throw SerialPortError.configurationFailed(operation: "tcgetattr", errno: err, message: errnoString(err))
        }

        // Raw 8N1 mode
        unsafe cfmakeraw(&tio)
        tio.c_cflag |= tcflag_t(CLOCAL | CREAD)
        tio.c_cflag &= ~tcflag_t(CSIZE | PARENB | CSTOPB)
        tio.c_cflag |= tcflag_t(CS8)

        if configuration.hardwareFlowControl {
            tio.c_cflag |= tcflag_t(CRTSCTS)
        } else {
            tio.c_cflag &= ~tcflag_t(CRTSCTS)
        }

        // Disable software flow control (XON/XOFF would corrupt binary LocalTalk frames)
        tio.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)

        // Non-blocking read behavior with O_NONBLOCK: set VMIN=1, VTIME=0 per POSIX.1-2017
        // §11.1.7 ("Non-Canonical Mode Input Processing"). With VMIN=0, VTIME=0, Darwin/POSIX
        // termios returns 0 (indistinguishable from EOF) when no bytes are buffered even under
        // O_NONBLOCK, causing drainReadableBytes() to close the port after the very first chunk.
        // With VMIN=1, VTIME=0 and O_NONBLOCK, empty reads return -1/EAGAIN while genuine peer
        // hangup (PTY master closed / USB adapter unplugged) still returns 0 (EOF).
        unsafe withMutablePointerCompat(to: &tio.c_cc) { ptr in
            unsafe ptr.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { cc in
                unsafe cc[Int(VMIN)] = 1
                unsafe cc[Int(VTIME)] = 0
            }
        }

        #if os(Linux)
        let speedConstant = try Self.linuxBaudConstant(for: configuration.baudRate)
        if unsafe cfsetispeed(&tio, speedConstant) != 0 || cfsetospeed(&tio, speedConstant) != 0 {
            let err = errno
            throw SerialPortError.configurationFailed(operation: "cfsetspeed", errno: err, message: errnoString(err))
        }
        #elseif os(macOS)
        // Set a valid standard speed before tcsetattr; then override with IOSSIOSPEED for 1 Mbps.
        let initialSpeed: speed_t = configuration.baudRate <= 230_400 ? speed_t(configuration.baudRate) : speed_t(B230400)
        _ = unsafe cfsetispeed(&tio, initialSpeed)
        _ = unsafe cfsetospeed(&tio, initialSpeed)
        #endif

        guard unsafe tcsetattr(fd, TCSANOW, &tio) == 0 else {
            let err = errno
            throw SerialPortError.configurationFailed(operation: "tcsetattr", errno: err, message: errnoString(err))
        }

        #if os(macOS)
        // macOS requires IOSSIOSPEED after tcsetattr to set non-standard high rates like 1,000,000 baud.
        var desiredSpeed = speed_t(configuration.baudRate)
        if unsafe ioctl(fd, Self.iossiospeedRequest, &desiredSpeed) != 0 {
            let err = errno
            // Allow pseudo-terminals (ENOTTY/ENODEV) to still work in local diagnostics/tests
            // when baud rate isn't applicable, while failing hard on real serial devices.
            if err != ENOTTY && err != ENODEV {
                throw SerialPortError.configurationFailed(operation: "IOSSIOSPEED(\(configuration.baudRate))", errno: err, message: errnoString(err))
            }
        }
        #endif

        // Flush any stale bytes buffered in the USB-UART bridge before starting.
        _ = tcflush(fd, TCIOFLUSH)
    }

    #if os(Linux)
    private static func linuxBaudConstant(for baudRate: UInt32) throws -> speed_t {
        switch baudRate {
        case 1200: return speed_t(B1200)
        case 2400: return speed_t(B2400)
        case 4800: return speed_t(B4800)
        case 9600: return speed_t(B9600)
        case 19200: return speed_t(B19200)
        case 38400: return speed_t(B38400)
        case 57600: return speed_t(B57600)
        case 115200: return speed_t(B115200)
        case 230400: return speed_t(B230400)
        case 460800: return speed_t(B460800)
        case 500000: return speed_t(B500000)
        case 576000: return speed_t(B576000)
        case 921600: return speed_t(B921600)
        case 1_000_000: return speed_t(B1000000)
        case 1_152_000: return speed_t(B1152000)
        case 1_500_000: return speed_t(B1500000)
        case 2_000_000: return speed_t(B2000000)
        default:
            throw SerialPortError.unsupportedBaudRate(baudRate)
        }
    }
    #endif

    /// Drain all immediately available bytes from the non-blocking serial file descriptor
    /// into the `AsyncStream` continuation whenever `DispatchSourceRead` fires.
    private func drainReadableBytes() {
        let (currentFD, cont): (Int32, AsyncStream<Data>.Continuation?) = state.withLock { state in
            (state.fd, state.streamContinuation)
        }
        guard currentFD >= 0, let cont else { return }

        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            #if canImport(Darwin)
            let n = unsafe Darwin.read(currentFD, &buf, buf.count)
            #else
            let n = unsafe Glibc.read(currentFD, &buf, buf.count)
            #endif
            if n > 0 {
                cont.yield(Data(buf[0..<n]))
            } else if n == 0 {
                // EOF (USB adapter unplugged)
                closeSync()
                return
            } else {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                if err == EINTR {
                    continue
                }
                closeSync()
                return
            }
        }
    }

    /// Write the full payload to the non-blocking serial descriptor, using `poll(POLLOUT)`
    /// to yield cleanly whenever the TashTalk PIC deasserts hardware CTS backpressure
    /// (`lampmerchant/tashtalk/documentation/protocol.md`, "Flow Control").
    ///
    /// A device that takes nothing for ``SerialPortConfiguration/writeStallLimit`` counts as lost: the port is
    /// closed as if it had been unplugged, so that the writes waiting behind this one fail too.
    private func writeAllBlockingWithPoll(_ data: Data) throws {
        let currentFD: Int32 = state.withLock { $0.fd }
        guard currentFD >= 0 else { throw SerialPortError.notOpen }

        try unsafe data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            // Counted in waits, not read from a clock, which also runs while the computer sleeps.
            var stalled = Duration.zero
            while offset < total {
                #if canImport(Darwin)
                let written = unsafe Darwin.write(currentFD, base.advanced(by: offset), total - offset)
                #else
                let written = unsafe Glibc.write(currentFD, base.advanced(by: offset), total - offset)
                #endif

                if written > 0 {
                    offset += written
                    stalled = .zero
                    continue
                }
                // Treat `written == 0` like `EAGAIN` (do NOT read stale `errno`).
                let err = written == 0 ? EAGAIN : errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    // Wait for UART TX buffer / CTS to assert without spinning.
                    var pfd = pollfd(fd: currentFD, events: Int16(POLLOUT), revents: 0)
                    #if canImport(Darwin)
                    let pr = unsafe Darwin.poll(&pfd, 1, 200)
                    #else
                    let pr = unsafe Glibc.poll(&pfd, 1, 200)
                    #endif
                    if pr < 0 {
                        let pollErr = errno
                        if pollErr == EINTR { continue }
                        throw SerialPortError.writeFailed(errno: pollErr, message: errnoString(pollErr))
                    }
                    if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        throw SerialPortError.writeFailed(errno: EIO, message: "Serial device disconnected")
                    }
                    // Verify port wasn't closed while waiting
                    let stillOpen: Bool = state.withLock { $0.fd >= 0 }
                    guard stillOpen else { throw SerialPortError.notOpen }
                    if pr == 0 { stalled += .milliseconds(200) }
                    if let limit = configuration.writeStallLimit, stalled >= limit {
                        // Otherwise `close(2)` waits for the driver to send what the device does not take
                        // (`closing_wait` in Linux's setserial(8), 30 seconds).
                        _ = tcflush(currentFD, TCOFLUSH)
                        closeSync()
                        throw SerialPortError.writeFailed(errno: ETIMEDOUT, message: "The device stopped taking data")
                    }
                    continue
                }
                throw SerialPortError.writeFailed(errno: err, message: errnoString(err))
            }
        }
    }

    private func errnoString(_ code: Int32) -> String {
        unsafe String(cString: strerror(code))
    }
}

#endif // !os(WASI)

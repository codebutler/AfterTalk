// TashTalkWire.swift
// AppleTalkCore
//
// Pure-Swift, WASI-safe framing, CRC-16/SDLC FCS, LLAP packet codec,
// 256-bit node-ID bitmap, and host <-> TashTalk UART protocol codec.
//
// Verified against:
//   - Inside AppleTalk, Second Edition (1990), Ch. 1 (LLAP), Ch. 4 (DDP),
//     Appendix B (LLAP specification & SDLC FCS pp. B-20..B-22)
//   - Official TashTalk UART Protocol Specification (lampmerchant/tashtalk
//     documentation/protocol.md & tashtalkd reference implementation)
//
// UART physical parameters:
//   1,000,000 baud (1 Mbps), 8N1, mandatory RTS/CTS hardware flow control.
//
// Host -> TashTalk commands:
//   0x00              No Operation (1024x 0x00 resets receiver to command state)
//   0x01 <frame+FCS>  Transmit LLAP frame (raw bytes, no escaping, 2-byte FCS)
//   0x02 <32 bytes>   Set Node IDs (256-bit LSB-first bitmap; bits 0 & 255 clear)
//   0x03 <1 byte>     Set Features (v2.1+: bit 7 = TX CRC calc, bit 6 = RX CRC check)
//   0x04              Self-ID Query (v2 Self-ID extension; lampmerchant/tashtalk #2)
//
// TashTalk -> Host RX escape sequences (0x00 prefix):
//   0x00 0xFF         Literal 0x00 byte
//   0x00 0xFD         Frame Done (end of frame; verify CRC locally)
//   0x00 0xFE         Framing Error (discard current frame)
//   0x00 0xFA         Frame Aborted (discard current frame)
//   0x00 0xFC         Frame CRC Check Failed (v2.1+ with CRC checking; discard)
//   0x00 0xFB 'TT'vvv Self-ID Response (v2 Self-ID: 'TT' + 3 ASCII version digits)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Constants & URI Spec Parsing

/// Protocol constants, framing limits, and URI/path spec parsers for TashTalk USB
/// LocalTalk adapters and the LocalTalk Link Access Protocol (LLAP).
///
/// Authoritative specifications:
/// - *Inside AppleTalk, Second Edition* (1990), Ch. 1 (LLAP, pp. 1-4–1-15),
///   Appendix B (LLAP formal spec, p. B-3), Appendix C (p. C-3).
/// - `lampmerchant/tashtalk` `documentation/protocol.md` (Host ↔ TashTalk UART protocol).
public enum TashTalkConstants {
    /// Standard TashTalk host UART baud rate: 1,000,000 baud (1 Mbps), 8N1, mandatory RTS/CTS
    /// (`lampmerchant/tashtalk` README & `documentation/protocol.md`).
    public static let defaultBaudRate: UInt32 = 1_000_000

    // Host -> TashTalk UART command bytes (`documentation/protocol.md`, "Commands").
    /// `0x00` No Operation — ignored by the PIC UART state machine; 1024 consecutive NOPs
    /// guarantee returning the receiver to awaiting a command byte.
    public static let cmdNOP: UInt8 = 0x00
    /// `0x01` Transmit Frame — followed immediately by raw LLAP frame bytes plus 2-byte SDLC FCS.
    public static let cmdTransmitFrame: UInt8 = 0x01
    /// `0x02` Set Node IDs — followed by 32-byte (256-bit) LSB-first node-ID response bitmap.
    public static let cmdSetNodeIDs: UInt8 = 0x02
    /// `0x03` Set Features (firmware v2.1.0+) — followed by 1-byte optional feature bitmask.
    public static let cmdSetFeatures: UInt8 = 0x03
    /// `0x04` Self-ID Query (TashTalk v2 Self-ID extension, `lampmerchant/tashtalk #2`) —
    /// elicits `0x00 0xFB 'T' 'T' <major><minor><patch>` ASCII response so hosts can
    /// auto-discover attached TashTalk USB bridges without manual `/dev/cu.*` selection.
    public static let cmdSelfID: UInt8 = 0x04

    /// Number of consecutive `0x00` NOP bytes guaranteed to resynchronize TashTalk's UART
    /// receiver to the command-awaiting state (`documentation/protocol.md`, "0x00 - No Operation").
    public static let resetNOPCount = 1024

    /// Wire byte length of the 256-bit node-ID bitmap following `0x02` (`documentation/protocol.md`).
    public static let nodeBitmapLength = 32

    // TashTalk -> Host in-band escape sequences (`documentation/protocol.md`, "Escape Sequences").
    /// Lead-in byte (`0x00`) introducing every 2-byte in-band TashTalk → Host escape sequence.
    public static let escapePrefix: UInt8 = 0x00
    /// Second byte (`0xFF`) of `0x00 0xFF` — represents a literal `0x00` byte in the received frame.
    public static let escapeLiteralZero: UInt8 = 0xFF
    /// Second byte (`0xFD`) of `0x00 0xFD` — Frame Done (end of frame with no link-layer errors).
    public static let escapeFrameDone: UInt8 = 0xFD
    /// Second byte (`0xFE`) of `0x00 0xFE` — Framing Error (six consecutive '1' bits not forming a flag).
    public static let escapeFramingError: UInt8 = 0xFE
    /// Second byte (`0xFA`) of `0x00 0xFA` — Frame Aborted (sender stopped without closing flag).
    public static let escapeFrameAborted: UInt8 = 0xFA
    /// Second byte (`0xFC`) of `0x00 0xFC` — Frame CRC Check Failed (v2.1.0+ with CRC Checking enabled).
    public static let escapeCRCFailed: UInt8 = 0xFC
    /// Second byte (`0xFB`) of `0x00 0xFB` — TashTalk v2 Self-ID response prefix (`lampmerchant/tashtalk #2`),
    /// followed immediately by 2-byte ASCII magic `"TT"` (`0x54 0x54`) and 3 ASCII version digits.
    public static let escapeSelfID: UInt8 = 0xFB
    /// Fixed byte length of the Self-ID payload immediately following `0x00 0xFB` (`"TT"` + 3 ASCII digits).
    public static let selfIDPayloadLength = 5
    /// Canonical token denoting automatic TashTalk v2 Self-ID USB serial bridge discovery.
    public static let autoDeviceToken = "auto"

    // LLAP frame type values (*Inside AppleTalk, 2nd Ed.*, Ch. 1 p. 1-5 & Appendix B p. B-3).
    /// LLAP type `0x01`: Short DDP header (5 bytes + up to 586 bytes data; Ch. 4 p. 4-14).
    public static let lapDDPShort: UInt8 = 0x01
    /// LLAP type `0x02`: Extended/Long DDP header (13 bytes + up to 586 bytes data; Ch. 4 p. 4-16).
    public static let lapDDPLong: UInt8 = 0x02
    /// LLAP type `0x81`: Dynamic node-ID enquiry control frame (`dst == src == candidate`; Ch. 1 p. 1-11).
    public static let lapENQ: UInt8 = 0x81
    /// LLAP type `0x82`: Dynamic node-ID collision acknowledgement (`dst == src == owner`; Ch. 1 p. 1-11).
    public static let lapACK: UInt8 = 0x82
    /// LLAP type `0x84`: Request-to-Send control frame (handled automatically by TashTalk firmware).
    public static let lapRTS: UInt8 = 0x84
    /// LLAP type `0x85`: Clear-to-Send control frame (handled automatically by TashTalk firmware).
    public static let lapCTS: UInt8 = 0x85

    // LLAP frame size limits (*Inside AppleTalk, 2nd Ed.*, Appendix B p. B-3 & Appendix C p. C-3).
    /// LLAP header size: 1-byte `dstNode` + 1-byte `srcNode` + 1-byte `lapType`.
    public static let llapHeaderSize = 3
    /// HDLC/SDLC 16-bit Frame Check Sequence trailer size (2 bytes, little-endian).
    public static let fcsSize = 2
    /// Minimum complete LLAP frame including FCS: 3-byte control header + 2-byte FCS.
    public static let minFrameWithFCS = llapHeaderSize + fcsSize // 5 bytes (control frame)
    /// Maximum LLAP data field length (excluding 3-byte LLAP header and 2-byte FCS).
    public static let maxLLAPPayload = 600
    /// Maximum LLAP frame size excluding 2-byte FCS (`3 + 600`).
    public static let maxFrameWithoutFCS = llapHeaderSize + maxLLAPPayload // 603 bytes
    /// Maximum complete LLAP frame size on the wire including 2-byte FCS (`3 + 600 + 2`).
    public static let maxFrameWithFCS = maxFrameWithoutFCS + fcsSize // 605 bytes

    /// Default dynamic node-ID ENQ probe repetition count (adapted for TashTalk firmware CSMA/CA).
    public static let defaultProbeCount = 10
    /// Default spacing between consecutive ENQ probes during dynamic node-ID acquisition.
    public static let defaultProbeInterval: Duration = .milliseconds(25)

    /// Interface URI scheme prefix used by Chooser, CLI, and GUI (`tashtalk:///dev/...`).
    public static let interfacePrefix = "tashtalk://"

    /// Canonical interface string for a TashTalk serial device path.
    public static func interfaceString(device: String) -> String {
        let trimmed = trimWhitespace(device)
        if hasCaseInsensitivePrefix(trimmed, interfacePrefix) {
            return trimmed
        }
        return "\(interfacePrefix)\(trimmed)"
    }

    /// Parse `"tashtalk:///dev/cu.usbserial-..."`, `"tashtalk:/dev/ttyUSB0"`,
    /// or a raw device path (`"/dev/cu.usbserial-..."`, `"/dev/ttyUSB0"`) into
    /// the underlying serial device path.
    public static func parseSpec(_ spec: String) -> String? {
        let trimmed = trimWhitespace(spec)
        guard !trimmed.isEmpty else { return nil }

        if hasCaseInsensitivePrefix(trimmed, interfacePrefix) {
            let rest = String(trimmed.dropFirst(interfacePrefix.count))
            return rest.isEmpty ? nil : rest
        }
        if hasCaseInsensitivePrefix(trimmed, "tashtalk:") {
            let rest = String(trimmed.dropFirst("tashtalk:".count))
            return rest.isEmpty ? nil : rest
        }
        if trimmed.hasPrefix("/") {
            return trimmed
        }
        if trimmed.lowercased() == autoDeviceToken {
            return autoDeviceToken
        }
        return nil
    }

    /// Returns `true` when `spec` requests automatic TashTalk v2 Self-ID bridge discovery
    /// (`"auto"`, `"tashtalk://auto"`, `"tashtalk:auto"`, or empty).
    public static func isAutoSpec(_ spec: String) -> Bool {
        let trimmed = trimWhitespace(spec)
        if trimmed.isEmpty { return true }
        let parsed = parseSpec(trimmed) ?? trimmed
        return parsed.lowercased() == autoDeviceToken
    }

    /// Returns true if a string looks like a TashTalk URI or POSIX USB serial device path.
    public static func isTashTalkInterface(_ spec: String) -> Bool {
        let trimmed = trimWhitespace(spec)
        if hasCaseInsensitivePrefix(trimmed, interfacePrefix) || hasCaseInsensitivePrefix(trimmed, "tashtalk:") {
            return true
        }
        return isSerialDevicePath(trimmed)
    }

    /// Returns true if a path matches common macOS/Linux USB serial device paths.
    public static func isSerialDevicePath(_ path: String) -> Bool {
        let trimmed = trimWhitespace(path)
        guard trimmed.hasPrefix("/dev/") else { return false }
        let name = String(trimmed.dropFirst("/dev/".count))
        return name.hasPrefix("cu.usbserial")
            || name.hasPrefix("cu.usbmodem")
            || name.hasPrefix("tty.usbserial")
            || name.hasPrefix("tty.usbmodem")
            || name.hasPrefix("ttyUSB")
            || name.hasPrefix("ttyACM")
            || name.hasPrefix("ttyAMA")
            || name.hasPrefix("serial/")
    }

    /// Extract a short human-readable device name from a TashTalk URI or `/dev/...` path.
    public static func shortDeviceName(for spec: String) -> String {
        let path = parseSpec(spec) ?? spec
        if let lastSlash = path.lastIndex(of: "/") {
            let tail = String(path[path.index(after: lastSlash)...])
            if !tail.isEmpty { return tail }
        }
        return path
    }

    public static func trimWhitespace(_ s: String) -> String {
        var slice = s[...]
        while let first = slice.first, first.isWhitespace {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last.isWhitespace {
            slice = slice.dropLast()
        }
        return String(slice)
    }

    static func hasCaseInsensitivePrefix(_ s: String, _ prefix: String) -> Bool {
        guard s.count >= prefix.count else { return false }
        return s.prefix(prefix.count).lowercased() == prefix.lowercased()
    }
}

// MARK: - TashTalk Firmware v2.1 Optional Features

/// Optional features configured by the `0x03` Set Features command (v2.1.0+).
public struct TashTalkFeatures: OptionSet, Equatable, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        // Bits 5-0 are reserved and must remain clear per protocol.md.
        self.rawValue = rawValue & 0xC0
    }

    /// Bit 7: Firmware calculates CRCs for all outbound frames.
    public static let crcCalculation = TashTalkFeatures(rawValue: 0x80)
    /// Bit 6: Firmware checks CRCs for all inbound frames and emits `0x00 0xFC` on failure.
    public static let crcChecking = TashTalkFeatures(rawValue: 0x40)
}

// MARK: - TashTalk v2 Self-ID Response

/// Decoded TashTalk v2 Self-ID response elicited by host command `0x04`
/// (`lampmerchant/tashtalk` issue #2 / v2 Self-ID extension).
///
/// Wire format emitted by TashTalk firmware on UART RX:
/// ```
/// [0x00][0xFB]  In-band Self-ID escape prefix
/// [0x54][0x54]  ASCII magic "TT"
/// [d0][d1][d2]  3-byte ASCII firmware revision digits (e.g. "213" -> v2.1.3)
/// ```
public struct TashTalkSelfID: Equatable, Hashable, Codable, Sendable {
    /// Expected 2-byte ASCII signature (`"TT"`, bytes `0x54 0x54`).
    public static let magicBytes: [UInt8] = [0x54, 0x54]

    /// 2-character ASCII signature (`"TT"`).
    public let magic: String
    /// Raw 3-character ASCII revision string as received on the wire (e.g. `"213"`).
    public let rawVersion: String
    /// Major firmware revision number (e.g. `2`).
    public let major: Int
    /// Minor firmware revision number (e.g. `1`).
    public let minor: Int
    /// Patch firmware revision number (e.g. `3`).
    public let patch: Int

    /// Create a structured Self-ID value from numeric firmware version components (`0...9`).
    public init(major: Int, minor: Int, patch: Int) {
        let mj = max(0, min(9, major))
        let mn = max(0, min(9, minor))
        let pt = max(0, min(9, patch))
        self.magic = "TT"
        self.major = mj
        self.minor = mn
        self.patch = pt
        self.rawVersion = "\(mj)\(mn)\(pt)"
    }

    /// Parse the 5-byte Self-ID payload immediately following `0x00 0xFB` (`"TT"` + 3 ASCII digits).
    ///
    /// Returns `nil` if the magic bytes do not equal `"TT"` (`0x54 0x54`) or any version byte is
    /// not an ASCII decimal digit (`0x30...0x39`).
    public static func parse(payloadBytes bytes: [UInt8]) -> TashTalkSelfID? {
        guard bytes.count == TashTalkConstants.selfIDPayloadLength,
              bytes[0] == magicBytes[0],
              bytes[1] == magicBytes[1],
              (0x30...0x39).contains(bytes[2]),
              (0x30...0x39).contains(bytes[3]),
              (0x30...0x39).contains(bytes[4]) else {
            return nil
        }
        return TashTalkSelfID(
            major: Int(bytes[2] - 0x30),
            minor: Int(bytes[3] - 0x30),
            patch: Int(bytes[4] - 0x30)
        )
    }

    /// Dotted human-readable firmware version string (e.g. `"2.1.3"`).
    public var displayVersion: String {
        "\(major).\(minor).\(patch)"
    }

    /// `true` when this firmware revision supports `0x03` Set Features (v2.1.0+,
    /// `lampmerchant/tashtalk/documentation/protocol.md`).
    public var supportsSetFeatures: Bool {
        major > 2 || (major == 2 && minor >= 1)
    }

    /// Raw 5-byte payload (`'T' 'T' <major> <minor> <patch>`) without the `0x00 0xFB` escape prefix.
    public var payloadBytes: [UInt8] {
        [
            Self.magicBytes[0],
            Self.magicBytes[1],
            UInt8(0x30 + major),
            UInt8(0x30 + minor),
            UInt8(0x30 + patch),
        ]
    }
}

// MARK: - HDLC/SDLC LocalTalk FCS (CRC-16-CCITT)

/// Standard SDLC / HDLC / LocalTalk 16-bit Frame Check Sequence (Inside AppleTalk
/// 2nd Ed., Appendix B pp. B-20–B-22).
///
/// Parameters:
///   - Polynomial: x^16 + x^12 + x^5 + 1 (reflected `0x8408`)
///   - Initial register: `0xFFFF`
///   - Final XOR (ones' complement): `0xFFFF`
///   - Wire byte order: little-endian (`fcs & 0xFF`, `fcs >> 8`)
///   - Verification residue (register before final XOR over frame + 2 FCS bytes): `0xF0B8` (61624)
public enum LocalTalkFCS {
    /// Expected CRC register value after feeding a valid frame including its 2 FCS bytes.
    public static let validResidue: UInt16 = 0xF0B8

    /// Precomputed 256-entry reflected CRC-16 lookup table for the SDLC/HDLC generator
    /// polynomial `G(x) = x^16 + x^12 + x^5 + 1` (reflected `0x8408` for LSB-first transmission;
    /// *Inside AppleTalk, 2nd Ed.*, Appendix B pp. B-20–B-22).
    public static let table: [UInt16] = {
        var lut = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt16(i)
            // Reflect bit-by-bit (LSB first) matching Zilog Z8530 SCC SDLC CRC shift register
            for _ in 0..<8 {
                if (crc & 0x0001) != 0 {
                    crc = (crc >> 1) ^ 0x8408
                } else {
                    crc >>= 1
                }
            }
            lut[i] = crc
        }
        return lut
    }()

    /// Streaming CRC-16/SDLC accumulator (*Inside AppleTalk, 2nd Ed.*, Appendix B pp. B-20–B-22).
    ///
    /// Preset to `0xFFFF`. After feeding frame bytes (without FCS), `byte1` and `byte2` yield
    /// the ones'-complemented FCS in wire order. After feeding a valid frame *including* its
    /// 2 trailing FCS bytes, `register == LocalTalkFCS.validResidue` (`0xF0B8`).
    public struct Accumulator: Equatable, Sendable {
        /// Current 16-bit reflected CRC shift register value (preset `0xFFFF`).
        public private(set) var register: UInt16 = 0xFFFF

        /// Create a new accumulator preset to `0xFFFF` per SDLC FCS specification.
        public init() {}

        /// Reset the CRC register to its initial `0xFFFF` preset state.
        public mutating func reset() {
            register = 0xFFFF
        }

        /// Update the reflected CRC register with a single incoming or outgoing byte.
        public mutating func feed(_ byte: UInt8) {
            // Table-driven byte-at-a-time update equivalent to 8 LSB-first shifts with poly 0x8408
            let idx = Int((register & 0x00FF) ^ UInt16(byte))
            register = LocalTalkFCS.table[idx] ^ (register >> 8)
        }

        /// Update the reflected CRC register with a sequence of bytes.
        public mutating func feed(_ bytes: some Sequence<UInt8>) {
            for b in bytes {
                feed(b)
            }
        }

        /// Final inverted 16-bit FCS value.
        public var fcs: UInt16 {
            register ^ 0xFFFF
        }

        /// First FCS byte transmitted on the wire (low byte of inverted register).
        public var byte1: UInt8 {
            UInt8((register & 0x00FF) ^ 0xFF)
        }

        /// Second FCS byte transmitted on the wire (high byte of inverted register).
        public var byte2: UInt8 {
            UInt8((register >> 8) ^ 0xFF)
        }

        /// True if all bytes of a frame plus its 2 trailing FCS bytes have been fed
        /// and match the SDLC residue (`0xF0B8`).
        public var isValidResidue: Bool {
            register == LocalTalkFCS.validResidue
        }
    }

    /// Compute the inverted 16-bit FCS for a frame (without trailing FCS bytes).
    public static func compute(_ bytes: some Sequence<UInt8>) -> UInt16 {
        var acc = Accumulator()
        acc.feed(bytes)
        return acc.fcs
    }

    /// Compute the two wire-order FCS bytes `(byte1, byte2)` for a frame.
    public static func fcsBytes(for bytes: some Sequence<UInt8>) -> (UInt8, UInt8) {
        var acc = Accumulator()
        acc.feed(bytes)
        return (acc.byte1, acc.byte2)
    }

    /// Return a copy of `frameWithoutFCS` with its 2-byte SDLC FCS appended.
    public static func appendFCS(to frameWithoutFCS: Data) -> Data {
        let (b1, b2) = fcsBytes(for: frameWithoutFCS)
        var out = Data(capacity: frameWithoutFCS.count + 2)
        out.append(frameWithoutFCS)
        out.append(b1)
        out.append(b2)
        return out
    }

    /// Verify a complete LLAP frame including its 2 trailing FCS bytes.
    public static func verify(frameWithFCS: Data) -> Bool {
        guard frameWithFCS.count >= TashTalkConstants.minFrameWithFCS else { return false }
        var acc = Accumulator()
        acc.feed(frameWithFCS)
        return acc.isValidResidue
    }
}

// MARK: - 256-Bit Node ID Bitmap

/// 256-bit (32-byte) node-ID bitmap for TashTalk command `0x02` (Set Node IDs).
///
/// Bit `nodeID % 8` of byte `nodeID / 8` controls whether TashTalk automatically
/// answers `ENQ` and `RTS` control frames on behalf of `nodeID`.
/// Per protocol.md, node IDs `0x00` and `0xFF` are invalid on LocalTalk and are
/// always kept cleared (setting bit 255 prevents broadcast data frames).
public struct TashTalkNodeBitmap: Equatable, Hashable, Sendable {
    private var storage: [UInt8]

    /// Empty bitmap (TashTalk responds to no node IDs).
    public init() {
        self.storage = [UInt8](repeating: 0, count: TashTalkConstants.nodeBitmapLength)
    }

    /// Build a bitmap containing the specified valid LocalTalk node IDs (`1...254`).
    public init(nodeIDs: some Sequence<UInt8>) {
        self.storage = [UInt8](repeating: 0, count: TashTalkConstants.nodeBitmapLength)
        for id in nodeIDs {
            insert(id)
        }
    }

    /// Build a bitmap claiming all valid LocalTalk node IDs (`1...254`) except `excluding`.
    /// Useful for bridging / multi-node router configurations.
    public static func allValidNodes(excluding: Set<UInt8> = []) -> TashTalkNodeBitmap {
        var bitmap = TashTalkNodeBitmap()
        for id in UInt8(1)...UInt8(254) where !excluding.contains(id) {
            bitmap.insert(id)
        }
        return bitmap
    }

    /// Set the bit for `nodeID` (ignores `0x00` and `0xFF`).
    public mutating func insert(_ nodeID: UInt8) {
        guard nodeID >= 1 && nodeID <= 254 else { return }
        storage[Int(nodeID >> 3)] |= (1 << (nodeID & 0x07))
    }

    /// Clear the bit for `nodeID`.
    public mutating func remove(_ nodeID: UInt8) {
        storage[Int(nodeID >> 3)] &= ~(1 << (nodeID & 0x07))
    }

    /// Returns whether `nodeID` is enabled in this bitmap.
    public func contains(_ nodeID: UInt8) -> Bool {
        (storage[Int(nodeID >> 3)] & (1 << (nodeID & 0x07))) != 0
    }

    /// All enabled node IDs in ascending order.
    public var nodeIDs: [UInt8] {
        var result: [UInt8] = []
        for id in UInt8(1)...UInt8(254) where contains(id) {
            result.append(id)
        }
        return result
    }

    /// Raw 32-byte wire representation (bits 0 and 255 guaranteed clear).
    public var bytes: Data {
        Data(storage)
    }
}

// MARK: - LLAP Frame & Short/Long DDP Conversion

/// Errors raised when validating or encoding LLAP frames for TashTalk transmission.
public enum TashTalkWireError: Error, LocalizedError, Equatable, Sendable {
    case invalidControlFramePayload(Int)
    case invalidDataFramePayloadLength(Int)
    case dataLengthFieldMismatch(headerLength: Int, actualPayloadLength: Int)
    case invalidFrameLength(Int)

    public var errorDescription: String? {
        switch self {
        case .invalidControlFramePayload(let count):
            return "LLAP control frame must have 0 payload bytes (got \(count))"
        case .invalidDataFramePayloadLength(let count):
            return "LLAP data frame payload must be 2...600 bytes (got \(count))"
        case .dataLengthFieldMismatch(let headerLength, let actual):
            return "LLAP data length field (\(headerLength)) does not match payload size (\(actual))"
        case .invalidFrameLength(let count):
            return "Invalid LLAP frame length (\(count) bytes)"
        }
    }
}

/// An LLAP (LocalTalk Link Access Protocol) frame without its trailing 2-byte FCS.
public struct LLAPFrame: Equatable, Sendable {
    public let destinationNode: UInt8
    public let sourceNode: UInt8
    public let lapType: UInt8
    public let payload: Data

    public init(
        destinationNode: UInt8,
        sourceNode: UInt8,
        lapType: UInt8,
        payload: Data = Data()
    ) {
        self.destinationNode = destinationNode
        self.sourceNode = sourceNode
        self.lapType = lapType
        self.payload = payload
    }

    /// True when the high bit of `lapType` is set (`0x80...0xFF`, e.g. ENQ/ACK/RTS/CTS).
    public var isControlFrame: Bool {
        (lapType & 0x80) != 0
    }

    /// Validate LLAP framing rules required by both *Inside AppleTalk* and TashTalk firmware,
    /// then encode `[dstNode][srcNode][lapType][payload]` (without FCS).
    public func encodeWithoutFCS() throws -> Data {
        if isControlFrame {
            guard payload.isEmpty else {
                throw TashTalkWireError.invalidControlFramePayload(payload.count)
            }
            return Data([destinationNode, sourceNode, lapType])
        }

        // Data frame: payload must be 2..600 bytes and its low 10 bits of bytes 0..1
        // must equal payload.count so TashTalk firmware knows where the frame ends.
        guard payload.count >= 2 && payload.count <= TashTalkConstants.maxLLAPPayload else {
            throw TashTalkWireError.invalidDataFramePayloadLength(payload.count)
        }
        let s = payload.startIndex
        let declaredLen = (Int(payload[s] & 0x03) << 8) | Int(payload[s + 1])
        guard declaredLen == payload.count else {
            throw TashTalkWireError.dataLengthFieldMismatch(
                headerLength: declaredLen,
                actualPayloadLength: payload.count
            )
        }

        var out = Data(capacity: TashTalkConstants.llapHeaderSize + payload.count)
        out.append(destinationNode)
        out.append(sourceNode)
        out.append(lapType)
        out.append(payload)
        return out
    }

    /// Validate and encode the complete LLAP frame including its 2-byte SDLC FCS.
    public func encodeWithFCS() throws -> Data {
        let raw = try encodeWithoutFCS()
        return LocalTalkFCS.appendFCS(to: raw)
    }

    /// Decode an LLAP frame from raw bytes WITHOUT trailing FCS.
    public static func decode(frameWithoutFCS data: Data) -> LLAPFrame? {
        guard data.count >= TashTalkConstants.llapHeaderSize,
              data.count <= TashTalkConstants.maxFrameWithoutFCS else {
            return nil
        }
        let b = data.startIndex
        let dst = data[b]
        let src = data[b + 1]
        let type = data[b + 2]
        let payload = data.count > TashTalkConstants.llapHeaderSize
            ? Data(data[(b + TashTalkConstants.llapHeaderSize)..<data.endIndex])
            : Data()
        if (type & 0x80) != 0 {
            guard payload.isEmpty else { return nil }
        } else {
            guard payload.count >= 2 else { return nil }
        }
        return LLAPFrame(destinationNode: dst, sourceNode: src, lapType: type, payload: payload)
    }

    /// Verify SDLC FCS on `frameWithFCS`, strip the 2 FCS bytes, and decode the LLAP frame.
    public static func decodeVerified(frameWithFCS data: Data) -> LLAPFrame? {
        guard data.count >= TashTalkConstants.minFrameWithFCS,
              data.count <= TashTalkConstants.maxFrameWithFCS,
              LocalTalkFCS.verify(frameWithFCS: data) else {
            return nil
        }
        let withoutFCS = Data(data[data.startIndex..<(data.endIndex - TashTalkConstants.fcsSize)])
        return decode(frameWithoutFCS: withoutFCS)
    }

    /// Convert a Short DDP (`0x01`) or Long DDP (`0x02`) LLAP frame into a `DDPDatagram`.
    ///
    /// Per *Inside AppleTalk* Ch. 4 pp. 4-18–4-19, for Short DDP frames (`lapType == 0x01`),
    /// the missing source/destination node IDs are filled from the LLAP header and both
    /// network numbers default to `localNetwork` (`THIS-NET`, or `0` if unrouted).
    public func toDDPDatagram(localNetwork: UInt16 = 0) -> DDPDatagram? {
        guard lapType == TashTalkConstants.lapDDPShort || lapType == TashTalkConstants.lapDDPLong else {
            return nil
        }
        guard let parsed = DDPHelper.parse(payload, lapType: lapType) else { return nil }
        if lapType == TashTalkConstants.lapDDPShort {
            return DDPDatagram(
                source: AppleTalkAddress(
                    network: localNetwork,
                    node: sourceNode,
                    socket: parsed.source.socket
                ),
                destination: AppleTalkAddress(
                    network: localNetwork,
                    node: destinationNode,
                    socket: parsed.destination.socket
                ),
                protocolType: parsed.protocolType,
                payload: parsed.payload,
                hopCount: 0,
                checksum: 0,
                isShortHeader: true
            )
        }
        return parsed
    }

    /// Build an LLAP frame carrying either Short DDP (`0x01`) or Long DDP (`0x02`).
    ///
    /// Short DDP is only used when `preferShortDDP` is true AND both source and
    /// destination networks are `0` (or equal to the local unrouted segment, with
    /// `hopCount == 0` and `checksum == 0`), **AND** `protocolType != DDPConstants.protocolNBP`.
    ///
    /// **ImageWriter LocalTalk Option Card Quirk (`tashrouter PR #2`):**
    /// Classic ImageWriter II / LQ LocalTalk option cards unconditionally reply to Short DDP
    /// (`lapType = 0x01`) NBP `LkUp` packets by addressing the DDP source node instead of the
    /// requester socket inside the NBP tuple (*Inside AppleTalk* Ch. 8 p. 8-20). Always emitting
    /// Extended/Long DDP (`lapType = 0x02`) for NBP on LocalTalk guarantees ImageWriter cards
    /// deliver `LkUp-Reply` packets properly across both direct and routed LocalTalk links.
    public static func fromDDP(
        destination: AppleTalkAddress,
        source: AppleTalkAddress,
        nextHopNode: UInt8,
        protocolType: UInt8,
        payload: Data,
        hopCount: UInt8 = 0,
        checksum: UInt16 = 0,
        preferShortDDP: Bool = false
    ) -> LLAPFrame {
        // tashrouter PR #2: Never emit Short DDP for NBP on LocalTalk (ImageWriter LocalTalk card quirk).
        let canUseShort = preferShortDDP
            && protocolType != DDPConstants.protocolNBP
            && source.network == 0
            && destination.network == 0
            && hopCount == 0
            && checksum == 0

        if canUseShort {
            let ddpBytes = DDPHelper.buildShortHeader(
                destination: destination,
                source: source,
                protocolType: protocolType,
                payload: payload
            )
            return LLAPFrame(
                destinationNode: nextHopNode,
                sourceNode: source.node,
                lapType: TashTalkConstants.lapDDPShort,
                payload: ddpBytes
            )
        } else {
            let ddpBytes = DDPHelper.buildLongHeader(
                destination: destination,
                source: source,
                protocolType: protocolType,
                payload: payload,
                hopCount: hopCount,
                checksum: checksum
            )
            return LLAPFrame(
                destinationNode: nextHopNode,
                sourceNode: source.node,
                lapType: TashTalkConstants.lapDDPLong,
                payload: ddpBytes
            )
        }
    }

    /// Convenience builder for an LLAP ENQ control frame (`dst == src == candidate`).
    public static func enq(node: UInt8) -> LLAPFrame {
        LLAPFrame(destinationNode: node, sourceNode: node, lapType: TashTalkConstants.lapENQ)
    }

    /// Convenience builder for an LLAP ACK control frame (`dst == src == owner`).
    public static func ack(node: UInt8) -> LLAPFrame {
        LLAPFrame(destinationNode: node, sourceNode: node, lapType: TashTalkConstants.lapACK)
    }
}

// MARK: - TashTalk UART Frame Codec (Host <-> TashTalk)

/// Host ↔ TashTalk UART wire codec (`lampmerchant/tashtalk/documentation/protocol.md`).
///
/// - **Host → TashTalk:** Encodes `0x00` NOP / 1024-byte resync, `0x01` raw LLAP frame + FCS
///   transmission (no escaping on TX), `0x02` 32-byte node-ID bitmap, and `0x03` v2.1 features.
/// - **TashTalk → Host:** Decodes in-band `0x00`-escaped byte streams (`0xFF`/`0xFD`/`0xFE`/
///   `0xFA`/`0xFC`) via a streaming state machine (`RXDecoder`) with local SDLC FCS validation.
public enum TashTalkFrameCodec {
    // MARK: Host -> TashTalk Command Encoding

    /// Encode the 1024-byte `0x00` NOP sequence that resets TashTalk's UART receiver
    /// to awaiting a command byte.
    public static func encodeResetSequence() -> Data {
        Data(repeating: TashTalkConstants.cmdNOP, count: TashTalkConstants.resetNOPCount)
    }

    /// Encode a single `0x00` No Operation command.
    public static func encodeNOP() -> Data {
        Data([TashTalkConstants.cmdNOP])
    }

    /// Encode a `0x01` Transmit Frame command: `[0x01][raw LLAP frame][2-byte FCS]`.
    public static func encodeTransmit(_ frame: LLAPFrame) throws -> Data {
        let withFCS = try frame.encodeWithFCS()
        var out = Data(capacity: 1 + withFCS.count)
        out.append(TashTalkConstants.cmdTransmitFrame)
        out.append(withFCS)
        return out
    }

    /// Encode a `0x02` Set Node IDs command: `[0x02][32-byte 256-bit bitmap]`.
    public static func encodeSetNodeIDs(_ bitmap: TashTalkNodeBitmap) -> Data {
        var out = Data(capacity: 1 + TashTalkConstants.nodeBitmapLength)
        out.append(TashTalkConstants.cmdSetNodeIDs)
        out.append(bitmap.bytes)
        return out
    }

    /// Encode a `0x03` Set Features command (firmware v2.1.0+): `[0x03][flags]`.
    public static func encodeSetFeatures(_ features: TashTalkFeatures) -> Data {
        Data([TashTalkConstants.cmdSetFeatures, features.rawValue])
    }

    /// Encode a `0x04` Self-ID Query command (TashTalk v2 Self-ID extension,
    /// `lampmerchant/tashtalk #2`): `[0x04]`.
    public static func encodeSelfIDQuery() -> Data {
        Data([TashTalkConstants.cmdSelfID])
    }

    /// Encode a TashTalk → Host Self-ID response (`lampmerchant/tashtalk #2`):
    /// `[0x00][0xFB]['T']['T'][major][minor][patch]` (7 bytes total).
    public static func encodeSelfIDResponse(_ selfID: TashTalkSelfID) -> Data {
        var out = Data(capacity: 2 + TashTalkConstants.selfIDPayloadLength)
        out.append(TashTalkConstants.escapePrefix)
        out.append(TashTalkConstants.escapeSelfID)
        out.append(contentsOf: selfID.payloadBytes)
        return out
    }

    // MARK: TashTalk -> Host Escaped RX Framing (for virtual bus & tests)

    /// Encode raw LLAP frame bytes (including 2-byte FCS) into TashTalk -> Host escaped
    /// UART stream format: every `0x00` byte becomes `0x00 0xFF`, terminated by `0x00 0xFD`.
    public static func encodeEscapedRXBytes(_ frameWithFCS: Data, terminator: UInt8 = TashTalkConstants.escapeFrameDone) -> Data {
        var out = Data(capacity: frameWithFCS.count + 8)
        for byte in frameWithFCS {
            if byte == TashTalkConstants.escapePrefix {
                out.append(TashTalkConstants.escapePrefix)
                out.append(TashTalkConstants.escapeLiteralZero)
            } else {
                out.append(byte)
            }
        }
        out.append(TashTalkConstants.escapePrefix)
        out.append(terminator)
        return out
    }

    /// Encode an `LLAPFrame` (with FCS appended) into TashTalk -> Host escaped UART bytes.
    public static func encodeEscapedRXFrame(_ frame: LLAPFrame) throws -> Data {
        let withFCS = try frame.encodeWithFCS()
        return encodeEscapedRXBytes(withFCS)
    }

    // MARK: TashTalk -> Host Streaming RX Decoder

    /// Events emitted by `RXDecoder` as bytes arrive from TashTalk's UART.
    public enum RXEvent: Equatable, Sendable {
        /// A complete LLAP frame that passed local SDLC FCS verification.
        case frame(LLAPFrame)
        /// A frame terminated by `0x00 0xFD` failed FCS/length checks, or firmware reported `0x00 0xFC`.
        case crcError(Data)
        /// Firmware reported a framing error (`0x00 0xFE`).
        case framingError
        /// Firmware reported an aborted frame (`0x00 0xFA`).
        case frameAborted
        /// Firmware emitted a TashTalk v2 Self-ID response (`0x00 0xFB 'T' 'T' <ver>`,
        /// `lampmerchant/tashtalk #2`).
        case selfID(TashTalkSelfID)
    }

    /// Streaming state machine that unescapes TashTalk -> Host UART bytes,
    /// verifies SDLC CRC-16 FCS, and emits complete `LLAPFrame`s, Self-ID responses,
    /// or error events.
    public struct RXDecoder: Sendable {
        /// Maximum raw frame bytes buffered before treating line noise as overflow.
        private static let maxBufferedBytes = 1024

        private var buffer: [UInt8] = []
        private var crc = LocalTalkFCS.Accumulator()
        private var inEscape = false
        private var overflowed = false
        /// Active Self-ID collection buffer (`nil` when not reading a `0x00 0xFB` Self-ID response).
        private var selfIDBuffer: [UInt8]? = nil

        public private(set) var framesReceived: UInt64 = 0
        public private(set) var crcErrors: UInt64 = 0
        public private(set) var framingErrors: UInt64 = 0
        public private(set) var abortedFrames: UInt64 = 0
        public private(set) var selfIDResponses: UInt64 = 0

        public init() {
            buffer.reserveCapacity(TashTalkConstants.maxFrameWithFCS)
        }

        /// Reset decoder state (discards any partial frame or Self-ID in progress).
        public mutating func reset() {
            buffer.removeAll(keepingCapacity: true)
            crc.reset()
            inEscape = false
            overflowed = false
            selfIDBuffer = nil
        }

        /// Feed an arbitrary chunk of bytes (including single-byte UART fragments) into the
        /// TashTalk → Host unescaping state machine (`documentation/protocol.md`, "Escape Sequences",
        /// and `lampmerchant/tashtalk #2` Self-ID `0x00 0xFB 'TT' <ver>`).
        public mutating func feed(_ bytes: some Sequence<UInt8>) -> [RXEvent] {
            var events: [RXEvent] = []
            for byte in bytes {
                // Collect fixed 5-byte Self-ID payload ('T','T',d0,d1,d2) after `0x00 0xFB`
                // without disturbing any surrounding LLAP frame state.
                if var sid = selfIDBuffer {
                    let expectedIdx = sid.count
                    // Validate magic bytes 'T' 'T' (0x54, 0x54) eagerly so line noise never swallows frames.
                    if (expectedIdx == 0 || expectedIdx == 1) && byte != TashTalkSelfID.magicBytes[expectedIdx] {
                        selfIDBuffer = nil
                        if byte == TashTalkConstants.escapePrefix {
                            inEscape = true
                        } else {
                            appendDataByte(byte)
                        }
                        continue
                    }
                    sid.append(byte)
                    if sid.count == TashTalkConstants.selfIDPayloadLength {
                        selfIDBuffer = nil
                        if let parsed = TashTalkSelfID.parse(payloadBytes: sid) {
                            selfIDResponses &+= 1
                            events.append(.selfID(parsed))
                        }
                    } else {
                        selfIDBuffer = sid
                    }
                    continue
                }

                if inEscape {
                    inEscape = false
                    switch byte {
                    case TashTalkConstants.escapeLiteralZero:
                        // 0x00 0xFF -> literal 0x00 data byte inside the current LLAP frame
                        appendDataByte(0x00)

                    case TashTalkConstants.escapeFrameDone:
                        // 0x00 0xFD -> Frame Done; verify length (5..605) and SDLC FCS residue (0xF0B8)
                        // locally because v1.x/v2.0 firmware does not check data-frame CRCs.
                        if !overflowed
                            && buffer.count >= TashTalkConstants.minFrameWithFCS
                            && buffer.count <= TashTalkConstants.maxFrameWithFCS
                            && crc.isValidResidue,
                           let frame = LLAPFrame.decode(
                               frameWithoutFCS: Data(buffer[0..<(buffer.count - TashTalkConstants.fcsSize)])
                           ) {
                            framesReceived &+= 1
                            events.append(.frame(frame))
                        } else {
                            crcErrors &+= 1
                            events.append(.crcError(Data(buffer)))
                        }
                        resetFrameState()

                    case TashTalkConstants.escapeFramingError:
                        // 0x00 0xFE -> six consecutive '1' bits not forming a valid 0x7E SDLC flag; discard
                        framingErrors &+= 1
                        events.append(.framingError)
                        resetFrameState()

                    case TashTalkConstants.escapeFrameAborted:
                        // 0x00 0xFA -> sender stopped mid-frame without closing 0x7E flag; discard
                        abortedFrames &+= 1
                        events.append(.frameAborted)
                        resetFrameState()

                    case TashTalkConstants.escapeCRCFailed:
                        // 0x00 0xFC -> v2.1.0+ firmware CRC Check Failed when feature bit 6 is enabled; discard
                        crcErrors &+= 1
                        events.append(.crcError(Data(buffer)))
                        resetFrameState()

                    case TashTalkConstants.escapeSelfID:
                        // 0x00 0xFB -> TashTalk v2 Self-ID response ('TT' + 3 ASCII digits; tashtalk #2).
                        // Collected out-of-band without disturbing any in-progress LLAP frame buffer.
                        selfIDBuffer = []

                    default:
                        // Unrecognized escape suffix: exit escape state per tashtalkd receiver.py
                        break
                    }
                } else if byte == TashTalkConstants.escapePrefix {
                    // Enter escape state; the next byte determines literal 0x00 vs frame event
                    inEscape = true
                } else {
                    appendDataByte(byte)
                }
            }
            return events
        }

        private mutating func appendDataByte(_ byte: UInt8) {
            if buffer.count < Self.maxBufferedBytes {
                buffer.append(byte)
                crc.feed(byte)
            } else {
                overflowed = true
            }
        }

        private mutating func resetFrameState() {
            buffer.removeAll(keepingCapacity: true)
            crc.reset()
            overflowed = false
        }
    }
}

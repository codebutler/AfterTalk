// TFTPWire.swift
// NetBootServer
//
// Pure-Swift, WASI-safe Trivial File Transfer Protocol (TFTP v2) wire codec,
// RFC 2347/2348/2349 option negotiation, strict path-traversal validator, and
// lock-step read-transfer state machine for serving Classic Mac Open Firmware
// `Mac OS ROM` bootloaders over UDP.
//
// Authoritative Specifications:
// - RFC 1350: The TFTP Protocol (Revision 2), July 1992 (§4, §5, §6, Appendix I)
// - RFC 1123: Requirements for Internet Hosts — Application and Support, §4.2.3.1
//             (Sorcerer's Apprentice Syndrome mitigation)
// - RFC 2347: TFTP Option Extension, May 1998 (§2, §4)
// - RFC 2348: TFTP Blocksize Option, May 1998 (§2)
// - RFC 2349: TFTP Timeout Interval and Transfer Size Options, May 1998 (§2, §3)

public import Foundation

// MARK: - Protocol Constants

/// Wire constants for TFTP v2 (RFC 1350) and option extensions (RFC 2347/2348/2349).
public enum TFTPConstants {
    /// Standard well-known TFTP server UDP port (RFC 1350 §4).
    public static let defaultPort: UInt16 = 69

    /// Default fixed DATA block payload size when `blksize` is not negotiated (RFC 1350 §5).
    public static let defaultBlockSize: Int = 512

    /// Minimum legal `blksize` value permitted by RFC 2348 §2.
    public static let minBlockSize: Int = 8

    /// Maximum legal `blksize` value permitted by RFC 2348 §2 (65535 - 20B IP - 8B UDP - 4B TFTP).
    public static let maxBlockSize: Int = 65_464

    /// Default server cap for negotiated `blksize` (1500B Ethernet MTU - 20B IPv4 - 8B UDP - 4B TFTP = 1468B)
    /// to avoid IP fragmentation on Classic Mac 10/100 Ethernet NICs and Open Firmware stacks.
    public static let defaultMaxBlockSize: Int = 1468

    /// Minimum legal `timeout` option in seconds (RFC 2349 §2).
    public static let minTimeoutSeconds: Int = 1

    /// Maximum legal `timeout` option in seconds (RFC 2349 §2).
    public static let maxTimeoutSeconds: Int = 255

    /// Longest `timeout` this server accepts. A longer one would let a client hold a socket
    /// and an open file for many minutes without acknowledging anything.
    public static let maxAcceptedTimeoutSeconds: Int = 30

    /// Default retransmission interval in seconds when the client does not negotiate `timeout`.
    public static let defaultTimeoutSeconds: Int = 3

    /// Default maximum retransmission attempts per block before aborting the transfer.
    public static let defaultMaxRetries: Int = 5

    /// Maximum RRQ/WRQ/OACK option datagram size (RFC 2347 §2 notes 512 octets for option requests).
    public static let maxControlPacketSize: Int = 512
}

// MARK: - Opcodes, Modes, and Error Codes

/// 16-bit big-endian TFTP packet opcodes (RFC 1350 §5, RFC 2347 §2).
///
/// Wire layout (first 2 bytes of every TFTP UDP datagram):
/// ```
///  0               1
/// +-------+-------+
/// |  0x00 | opcode|
/// +-------+-------+
/// ```
public enum TFTPOpcode: UInt16, Sendable, Equatable, CaseIterable {
    /// Read request (`RRQ`, RFC 1350 §5).
    case rrq = 1
    /// Write request (`WRQ`, RFC 1350 §5).
    case wrq = 2
    /// Data block (`DATA`, RFC 1350 §5).
    case data = 3
    /// Acknowledgment (`ACK`, RFC 1350 §5).
    case ack = 4
    /// Error (`ERROR`, RFC 1350 §5).
    case error = 5
    /// Option Acknowledgment (`OACK`, RFC 2347 §2).
    case oack = 6
}

/// TFTP transfer modes defined in RFC 1350 §5.
///
/// Mode strings are transmitted as case-insensitive NUL-terminated US-ASCII strings.
/// Classic Mac Open Firmware always requests `"octet"` (raw 8-bit binary).
public enum TFTPMode: String, Sendable, Equatable {
    /// Raw 8-bit binary mode (RFC 1350 §5). Required for `Mac OS ROM` and disk/kernel images.
    case octet = "octet"
    /// 8-bit NVT ASCII mode with CR/LF line conversion (RFC 1350 §5).
    case netascii = "netascii"
    /// Obsolete mail mode defined in RFC 1350 §5 (always rejected by NetBoot servers).
    case mail = "mail"

    /// Parse a case-insensitive RFC 1350 §5 mode string.
    public init?(wireValue: String) {
        switch wireValue.lowercased() {
        case "octet": self = .octet
        case "netascii": self = .netascii
        case "mail": self = .mail
        default: return nil
        }
    }
}

/// 16-bit big-endian TFTP error codes (RFC 1350 Appendix I & RFC 2347 §4).
public enum TFTPErrorCode: UInt16, Sendable, Equatable {
    /// Not defined, see error message if any (RFC 1350 Appendix I, code 0).
    case notDefined = 0
    /// File not found (RFC 1350 Appendix I, code 1).
    case fileNotFound = 1
    /// Access violation — e.g. path traversal attempt or write to read-only server (RFC 1350 Appendix I, code 2).
    case accessViolation = 2
    /// Disk full or allocation exceeded (RFC 1350 Appendix I, code 3).
    case diskFull = 3
    /// Illegal TFTP operation — e.g. malformed packet or unsupported WRQ (RFC 1350 Appendix I, code 4).
    case illegalOperation = 4
    /// Unknown transfer ID — UDP source port mismatch (RFC 1350 Appendix I, code 5).
    case unknownTransferID = 5
    /// File already exists (RFC 1350 Appendix I, code 6).
    case fileAlreadyExists = 6
    /// No such user (RFC 1350 Appendix I, code 7).
    case noSuchUser = 7
    /// Terminate transfer due to unacceptable option negotiation (RFC 2347 §4, code 8).
    case optionNegotiationFailed = 8
}

/// Ordered key-value option pair carried in RFC 2347 `RRQ`/`WRQ`/`OACK` packets.
///
/// RFC 2347 §2 mandates that both option names and option values are case-insensitive
/// NUL-terminated US-ASCII strings. Preserving order allows deterministic wire encoding
/// for interoperability with strict Open Firmware parsers.
public struct TFTPOption: Sendable, Equatable {
    /// Option name (e.g. `"blksize"`, `"tsize"`, `"timeout"`).
    public var name: String
    /// Option value encoded as ASCII text (e.g. `"1468"`, `"0"`, `"3"`).
    public var value: String

    /// Create a TFTP option entry.
    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// Decoding errors returned by ``TFTPPacket/parse(_:)``.
public enum TFTPWireError: Error, Sendable, Equatable {
    /// Packet is shorter than the 2-byte RFC 1350 §5 opcode header.
    case packetTooShort(actual: Int, minimum: Int)
    /// Unrecognized 16-bit opcode (not in `1...6`).
    case unknownOpcode(UInt16)
    /// Missing NUL terminator on a required ASCII field (filename, mode, option, or error message).
    case unterminatedString
    /// Missing or unrecognized RFC 1350 §5 transfer mode string.
    case invalidMode(String)
    /// Odd number of trailing NUL-terminated strings in an RFC 2347 option list.
    case malformedOptions
    /// `ACK` packet length was not exactly 4 bytes (RFC 1350 §5).
    case invalidAckLength(Int)
    /// `ERROR` packet had an invalid length or unknown error code.
    case invalidErrorPacket
}

// MARK: - TFTP Packet Codec

/// Wire-level representation of all 6 TFTP v2 + RFC 2347 packet types.
///
/// Packet layouts (all multi-byte integers are big-endian / network byte order):
/// - **RRQ / WRQ (RFC 1350 §5, RFC 2347 §2):**
///   `[2B opcode][filename][0x00][mode][0x00]([opt1][0x00][val1][0x00]...)`
/// - **DATA (RFC 1350 §5):**
///   `[2B opcode=3][2B blockNumber][0..blksize payload]`
/// - **ACK (RFC 1350 §5):**
///   `[2B opcode=4][2B blockNumber]`
/// - **ERROR (RFC 1350 §5):**
///   `[2B opcode=5][2B errorCode][message][0x00]`
/// - **OACK (RFC 2347 §2):**
///   `[2B opcode=6]([opt1][0x00][val1][0x00]...)`
public enum TFTPPacket: Sendable, Equatable {
    /// Read Request (`opcode = 1`, RFC 1350 §5 + RFC 2347 §2 options).
    case rrq(filename: String, mode: TFTPMode, options: [TFTPOption])
    /// Write Request (`opcode = 2`, RFC 1350 §5 + RFC 2347 §2 options).
    case wrq(filename: String, mode: TFTPMode, options: [TFTPOption])
    /// Data block (`opcode = 3`, RFC 1350 §5).
    case data(blockNumber: UInt16, payload: Data)
    /// Acknowledgment (`opcode = 4`, RFC 1350 §5).
    case ack(blockNumber: UInt16)
    /// Error response (`opcode = 5`, RFC 1350 §5).
    case error(code: TFTPErrorCode, message: String)
    /// Option Acknowledgment (`opcode = 6`, RFC 2347 §2).
    case oack(options: [TFTPOption])

    /// Decode a raw UDP datagram into a ``TFTPPacket`` per RFC 1350 §5 and RFC 2347 §2.
    ///
    /// - Parameter bytes: Complete UDP payload bytes.
    /// - Throws: ``TFTPWireError`` if the packet is truncated, uses an unknown opcode,
    ///   lacks required NUL terminators, or has malformed RFC 2347 option pairs.
    public static func parse(_ bytes: Data) throws -> TFTPPacket {
        // Every TFTP packet starts with a 2-byte big-endian opcode (RFC 1350 §5).
        guard bytes.count >= 2 else {
            throw TFTPWireError.packetTooShort(actual: bytes.count, minimum: 2)
        }
        let raw = Array(bytes)
        let rawOpcode = (UInt16(raw[0]) << 8) | UInt16(raw[1])
        guard let opcode = TFTPOpcode(rawValue: rawOpcode) else {
            throw TFTPWireError.unknownOpcode(rawOpcode)
        }

        switch opcode {
        case .rrq, .wrq:
            // RFC 1350 §5: filename\0 mode\0 followed by zero or more RFC 2347 §2 opt\0 val\0 pairs.
            var cursor = 2
            guard let filename = readNullTerminatedASCII(raw, from: &cursor),
                  let modeString = readNullTerminatedASCII(raw, from: &cursor) else {
                throw TFTPWireError.unterminatedString
            }
            guard let mode = TFTPMode(wireValue: modeString) else {
                throw TFTPWireError.invalidMode(modeString)
            }
            let options = try parseOptionPairs(raw, from: &cursor)
            return opcode == .rrq
                ? .rrq(filename: filename, mode: mode, options: options)
                : .wrq(filename: filename, mode: mode, options: options)

        case .data:
            // RFC 1350 §5: 2B opcode + 2B block# + 0..blksize bytes of data.
            guard raw.count >= 4 else {
                throw TFTPWireError.packetTooShort(actual: raw.count, minimum: 4)
            }
            let blockNumber = (UInt16(raw[2]) << 8) | UInt16(raw[3])
            let payload = raw.count > 4 ? Data(raw[4...]) : Data()
            return .data(blockNumber: blockNumber, payload: payload)

        case .ack:
            // RFC 1350 §5: ACK is strictly 4 bytes (2B opcode + 2B block#).
            guard raw.count == 4 else {
                throw TFTPWireError.invalidAckLength(raw.count)
            }
            let blockNumber = (UInt16(raw[2]) << 8) | UInt16(raw[3])
            return .ack(blockNumber: blockNumber)

        case .error:
            // RFC 1350 §5: 2B opcode + 2B errorCode + ErrMsg\0.
            // Some vintage clients omit the trailing NUL on empty messages; accept cleanly if >= 4 bytes.
            guard raw.count >= 4 else {
                throw TFTPWireError.packetTooShort(actual: raw.count, minimum: 4)
            }
            let rawCode = (UInt16(raw[2]) << 8) | UInt16(raw[3])
            let code = TFTPErrorCode(rawValue: rawCode) ?? .notDefined
            var cursor = 4
            let message: String
            if cursor < raw.count {
                if let parsed = readNullTerminatedASCII(raw, from: &cursor) {
                    message = parsed
                } else {
                    // Interop quirk: accept non-NUL-terminated error strings from older boot ROMs.
                    message = String(decoding: raw[4...], as: UTF8.self)
                }
            } else {
                message = ""
            }
            return .error(code: code, message: message)

        case .oack:
            // RFC 2347 §2: 2B opcode=6 followed by one or more opt\0 val\0 pairs.
            var cursor = 2
            let options = try parseOptionPairs(raw, from: &cursor)
            return .oack(options: options)
        }
    }

    /// Encode this packet into its RFC 1350 / RFC 2347 wire representation.
    public func encode() -> Data {
        var out = Data()
        switch self {
        case .rrq(let filename, let mode, let options):
            Self.appendBE16(&out, TFTPOpcode.rrq.rawValue)
            Self.appendCString(&out, filename)
            Self.appendCString(&out, mode.rawValue)
            for opt in options {
                Self.appendCString(&out, opt.name)
                Self.appendCString(&out, opt.value)
            }

        case .wrq(let filename, let mode, let options):
            Self.appendBE16(&out, TFTPOpcode.wrq.rawValue)
            Self.appendCString(&out, filename)
            Self.appendCString(&out, mode.rawValue)
            for opt in options {
                Self.appendCString(&out, opt.name)
                Self.appendCString(&out, opt.value)
            }

        case .data(let blockNumber, let payload):
            out.reserveCapacity(4 + payload.count)
            Self.appendBE16(&out, TFTPOpcode.data.rawValue)
            Self.appendBE16(&out, blockNumber)
            out.append(payload)

        case .ack(let blockNumber):
            out.reserveCapacity(4)
            Self.appendBE16(&out, TFTPOpcode.ack.rawValue)
            Self.appendBE16(&out, blockNumber)

        case .error(let code, let message):
            Self.appendBE16(&out, TFTPOpcode.error.rawValue)
            Self.appendBE16(&out, code.rawValue)
            Self.appendCString(&out, message)

        case .oack(let options):
            Self.appendBE16(&out, TFTPOpcode.oack.rawValue)
            for opt in options {
                Self.appendCString(&out, opt.name)
                Self.appendCString(&out, opt.value)
            }
        }
        return out
    }

    /// Read one NUL-terminated ASCII/UTF-8 string starting at `cursor`, advancing `cursor` past `0x00`.
    private static func readNullTerminatedASCII(_ bytes: [UInt8], from cursor: inout Int) -> String? {
        guard cursor < bytes.count else { return nil }
        var end = cursor
        while end < bytes.count && bytes[end] != 0 {
            end += 1
        }
        guard end < bytes.count else { return nil }
        let slice = bytes[cursor..<end]
        cursor = end + 1
        return String(decoding: slice, as: UTF8.self)
    }

    /// Parse zero or more trailing RFC 2347 §2 `(optName\0, optValue\0)` pairs.
    private static func parseOptionPairs(_ bytes: [UInt8], from cursor: inout Int) throws -> [TFTPOption] {
        var options: [TFTPOption] = []
        while cursor < bytes.count {
            guard let name = readNullTerminatedASCII(bytes, from: &cursor) else {
                throw TFTPWireError.unterminatedString
            }
            guard let value = readNullTerminatedASCII(bytes, from: &cursor) else {
                throw TFTPWireError.malformedOptions
            }
            options.append(TFTPOption(name: name, value: value))
        }
        return options
    }

    /// Append a 16-bit unsigned integer in network (big-endian) byte order.
    private static func appendBE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    /// Append UTF-8/ASCII bytes followed by a single `0x00` NUL terminator, stripping embedded NULs.
    private static func appendCString(_ data: inout Data, _ value: String) {
        for byte in value.utf8 where byte != 0 {
            data.append(byte)
        }
        data.append(0)
    }
}

// MARK: - Option Negotiation (RFC 2347 / 2348 / 2349)

/// Effective TFTP transfer parameters agreed between client and server during RRQ option negotiation.
public struct TFTPNegotiatedOptions: Sendable, Equatable {
    /// Active DATA payload size in bytes (512 default per RFC 1350 §5, or negotiated per RFC 2348 §2).
    public let blockSize: Int
    /// Active retransmission timeout interval in seconds (default 3s, or negotiated per RFC 2349 §2).
    public let timeoutSeconds: Int
    /// Total file size in bytes announced via `tsize` (RFC 2349 §3), if requested by the client.
    public let transferSize: UInt64?
    /// Exact RFC 2347 §2 option pairs to send in `OACK`. Empty means no options were negotiated
    /// and the server must skip `OACK` and immediately transmit `DATA(blockNumber: 1)`.
    public let oackOptions: [TFTPOption]

    /// Negotiate RFC 2348 (`blksize`) and RFC 2349 (`tsize`, `timeout`) options from a client `RRQ`.
    ///
    /// Rules enforced per RFC 2347 §2, RFC 2348 §2, and RFC 2349 §2–§3:
    /// - Unknown options are silently omitted from `OACK` (RFC 2347 §2).
    /// - `blksize` outside `8...65464` is ignored; values above `maxBlockSize` are clamped downward
    ///   to `maxBlockSize` as explicitly permitted by RFC 2348 §2 ("the server may respond with a
    ///   smaller value than the one requested").
    /// - `timeout` outside `1...30` is omitted; RFC 2349 §2 requires echoing the client's exact
    ///   value, so a longer one (up to 255 is legal) can only be accepted or declined.
    /// - `tsize` on RRQ (typically `"0"` from Open Firmware) returns the exact decimal `fileSize`.
    ///
    /// - Parameters:
    ///   - requested: Options parsed from the incoming `RRQ` packet.
    ///   - fileSize: Exact size of the requested file in bytes.
    ///   - maxBlockSize: Upper bound for negotiated `blksize` (default `1468` bytes).
    ///   - defaultTimeoutSeconds: Fallback timeout if `timeout` is not negotiated.
    public static func negotiate(
        requested: [TFTPOption],
        fileSize: UInt64,
        maxBlockSize: Int = TFTPConstants.defaultMaxBlockSize,
        defaultTimeoutSeconds: Int = TFTPConstants.defaultTimeoutSeconds
    ) -> TFTPNegotiatedOptions {
        var blockSize = TFTPConstants.defaultBlockSize
        var timeoutSeconds = defaultTimeoutSeconds
        var transferSize: UInt64? = nil
        var oack: [TFTPOption] = []
        let clampedMax = max(TFTPConstants.minBlockSize, min(maxBlockSize, TFTPConstants.maxBlockSize))

        for opt in requested {
            let key = opt.name.lowercased()
            switch key {
            case "blksize":
                // RFC 2348 §2: valid range 8..65464; server may negotiate downward to avoid fragmentation.
                if let parsed = Int(opt.value),
                   parsed >= TFTPConstants.minBlockSize,
                   parsed <= TFTPConstants.maxBlockSize {
                    let chosen = min(parsed, clampedMax)
                    blockSize = chosen
                    oack.append(TFTPOption(name: "blksize", value: "\(chosen)"))
                }

            case "tsize":
                // RFC 2349 §3: client sends "0" on RRQ; server replies with actual octet count.
                if UInt64(opt.value) != nil {
                    transferSize = fileSize
                    oack.append(TFTPOption(name: "tsize", value: "\(fileSize)"))
                }

            case "timeout":
                // RFC 2349 §2: server must echo the exact value if accepted.
                if let parsed = Int(opt.value),
                   parsed >= TFTPConstants.minTimeoutSeconds,
                   parsed <= TFTPConstants.maxAcceptedTimeoutSeconds {
                    timeoutSeconds = parsed
                    oack.append(TFTPOption(name: "timeout", value: "\(parsed)"))
                }

            default:
                // RFC 2347 §2: unrecognized options are omitted from OACK rather than failing the request.
                continue
            }
        }

        return TFTPNegotiatedOptions(
            blockSize: blockSize,
            timeoutSeconds: timeoutSeconds,
            transferSize: transferSize,
            oackOptions: oack
        )
    }
}

// MARK: - Path-Traversal Validation

/// Pure-Swift path validator preventing directory traversal in TFTP `RRQ` filenames.
///
/// Classic Mac Open Firmware frequently requests paths with a leading slash (e.g.
/// `"/NetBoot/MacOS9/Mac OS ROM"` or `"MacOS9.nbi/Mac OS ROM"`). This validator normalizes
/// leading slashes while strictly rejecting any `..` traversal component, backslash separator,
/// NUL byte, or drive prefix before filesystem lookup.
public enum TFTPPathValidator {
    /// Validate and normalize a raw TFTP `RRQ` filename into clean relative path components.
    ///
    /// - Parameter rawPath: Filename string received in a TFTP `RRQ` packet.
    /// - Returns: Non-empty array of sanitized path components, or `nil` if the path is unsafe
    ///   (empty, contains NUL/control characters, backslashes, `.` / `..` traversal segments, or
    ///   Windows drive letters).
    public static func sanitizeRelativeComponents(_ rawPath: String) -> [String]? {
        // Reject embedded NUL bytes, control characters, or Windows-style backslashes.
        guard !rawPath.isEmpty else { return nil }
        for scalar in rawPath.unicodeScalars {
            if scalar.value == 0 || scalar.value < 0x20 || scalar == "\\" {
                return nil
            }
        }

        // Open Firmware / BSDP boot file names often begin with "/" relative to the TFTP root.
        // Split at every "/" scalar, as the file system does, also at one that a combining mark follows.
        let trimmed = rawPath.unicodeScalars.drop(while: { $0 == "/" })
        guard !trimmed.isEmpty else { return nil }

        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        var components: [String] = []
        components.reserveCapacity(parts.count)

        for rawPart in parts.map({ String($0) }) {
            // Reject empty segments ("a//b" or trailing "/") and any "." / ".." traversal.
            if rawPart.isEmpty || rawPart == "." || rawPart == ".." {
                return nil
            }
            // Reject classic drive prefix tricks like "C:" or colon-injected paths.
            if rawPart.unicodeScalars.contains(":") {
                return nil
            }
            components.append(String(rawPart))
        }

        return components.isEmpty ? nil : components
    }

    #if !os(WASI)
    /// Resolve a TFTP `RRQ` path against `rootDirectory`, verifying symlink-resolved containment.
    ///
    /// Prevents both lexical traversal (`../../etc/passwd`) and symlink escape attacks by
    /// comparing `resolvingSymlinksInPath().standardizedFileURL` of the target file against
    /// the canonicalized `rootDirectory` prefix.
    ///
    /// - Parameters:
    ///   - requested: Raw filename from the client's `RRQ` packet.
    ///   - rootDirectory: Configured TFTP root directory URL.
    /// - Returns: Canonicalized file URL guaranteed to reside strictly inside `rootDirectory`,
    ///   or `nil` if the path is invalid or escapes `rootDirectory`.
    public static func resolveSafePath(requested: String, rootDirectory: URL) -> URL? {
        guard let components = sanitizeRelativeComponents(requested) else {
            return nil
        }

        let canonicalRoot = rootDirectory.resolvingSymlinksInPath().standardizedFileURL
        var candidate = canonicalRoot
        for component in components {
            candidate.appendPathComponent(component, isDirectory: false)
        }

        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = canonicalRoot.path.hasSuffix("/")
            ? canonicalRoot.path
            : canonicalRoot.path + "/"

        // Candidate must reside strictly beneath rootPrefix (never equal to rootDirectory itself).
        guard resolvedCandidate.path.hasPrefix(rootPrefix) else {
            return nil
        }
        return resolvedCandidate
    }
    #endif
}

// MARK: - Lock-Step Read Transfer State Machine

/// Action emitted by ``TFTPReadTransfer`` when processing an `RRQ`, `ACK`, or timeout event.
public enum TFTPTransferAction: Sendable, Equatable {
    /// Transmit this packet (`OACK` or `DATA`) to the client TID.
    case send(TFTPPacket)
    /// Transmit an `ERROR` packet and immediately tear down the session.
    case sendError(TFTPErrorCode, String)
    /// Ignore a duplicate or out-of-window ACK (RFC 1123 §4.2.3.1 Sorcerer's Apprentice mitigation).
    case ignore
    /// The client acknowledged the final short DATA block; transfer completed cleanly.
    case completed
    /// Maximum retransmission attempts exceeded; abort the session.
    case aborted
}

/// Pure-Swift, WASI-safe RFC 1350 §6 + RFC 2347 lock-step TFTP read transfer state machine.
///
/// Tracks the negotiated block size, byte cursor, 16-bit block number (with `65535 -> 0`
/// wraparound for files exceeding `65535 * blksize`), final zero-length block semantics when
/// `fileSize` is an exact multiple of `blockSize`, RFC 1123 §4.2.3.1 duplicate-ACK suppression,
/// and per-block retransmission counting.
public struct TFTPReadTransfer: Sendable, Equatable {
    /// Transfer lifecycle phase.
    public enum Phase: Sendable, Equatable {
        /// `OACK` has been transmitted; awaiting client `ACK(0)` per RFC 2347 §2.
        case awaitingOackAck
        /// `DATA(currentBlockNumber)` has been transmitted; awaiting `ACK(currentBlockNumber)`.
        case awaitingDataAck
        /// Final short `DATA` block was transmitted and acknowledged by the client.
        case completed
        /// Transfer aborted due to error or retry exhaustion.
        case failed
    }

    /// Negotiated RFC 2347/2348/2349 transfer parameters.
    public let negotiated: TFTPNegotiatedOptions
    /// Total file size in octets.
    public let fileSize: UInt64
    /// Maximum retransmission attempts before failing the transfer.
    public let maxRetries: Int

    /// Current state-machine phase.
    public private(set) var phase: Phase
    /// Block number of the currently unacknowledged packet (`0` during `awaitingOackAck`, `1...` for DATA).
    public private(set) var currentBlockNumber: UInt16
    /// Byte offset in the file corresponding to the start of the next block to transmit.
    public private(set) var nextByteOffset: UInt64
    /// Total file bytes successfully acknowledged by the client so far.
    public private(set) var bytesAcknowledged: UInt64
    /// Whether the currently in-flight `DATA` packet is the final packet (`payload.count < blockSize`).
    public private(set) var inFlightIsFinalBlock: Bool
    /// Number of retransmissions performed for the current unacknowledged packet.
    public private(set) var retryCount: Int
    /// Last transmitted packet kept for timeout retransmission (RFC 1350 §6).
    public private(set) var lastSentPacket: TFTPPacket

    /// Initialize a read transfer state machine and produce its initial outbound packet (`OACK` or `DATA(1)`).
    ///
    /// - Parameters:
    ///   - requestedOptions: RFC 2347 options parsed from the client `RRQ`.
    ///   - fileSize: Exact file length in bytes.
    ///   - maxBlockSize: Server blocksize upper bound (default `1468`).
    ///   - defaultTimeoutSeconds: Default retransmission interval in seconds.
    ///   - maxRetries: Maximum retransmissions per unacknowledged packet.
    ///   - readChunk: Closure reading up to `length` bytes starting at `offset` from the file.
    /// - Returns: The initialized state machine and the first packet to transmit.
    public static func start(
        requestedOptions: [TFTPOption],
        fileSize: UInt64,
        maxBlockSize: Int = TFTPConstants.defaultMaxBlockSize,
        defaultTimeoutSeconds: Int = TFTPConstants.defaultTimeoutSeconds,
        maxRetries: Int = TFTPConstants.defaultMaxRetries,
        readChunk: (_ offset: UInt64, _ length: Int) -> Data
    ) -> (transfer: TFTPReadTransfer, initialPacket: TFTPPacket) {
        let negotiated = TFTPNegotiatedOptions.negotiate(
            requested: requestedOptions,
            fileSize: fileSize,
            maxBlockSize: maxBlockSize,
            defaultTimeoutSeconds: defaultTimeoutSeconds
        )

        if !negotiated.oackOptions.isEmpty {
            // RFC 2347 §2: When at least one option is accepted, send OACK and wait for ACK(0).
            let oack = TFTPPacket.oack(options: negotiated.oackOptions)
            let transfer = TFTPReadTransfer(
                negotiated: negotiated,
                fileSize: fileSize,
                maxRetries: maxRetries,
                phase: .awaitingOackAck,
                currentBlockNumber: 0,
                nextByteOffset: 0,
                bytesAcknowledged: 0,
                inFlightIsFinalBlock: false,
                retryCount: 0,
                lastSentPacket: oack
            )
            return (transfer, oack)
        } else {
            // RFC 1350 §6: No options negotiated -> immediately transmit DATA block 1.
            let firstLen = Int(min(UInt64(negotiated.blockSize), fileSize))
            let chunk = firstLen > 0 ? readChunk(0, firstLen) : Data()
            let isReadable = chunk.count == firstLen
            let packet = isReadable
                ? TFTPPacket.data(blockNumber: 1, payload: chunk)
                : TFTPPacket.error(code: .notDefined, message: readFailedMessage)
            let isFinal = chunk.count < negotiated.blockSize
            let transfer = TFTPReadTransfer(
                negotiated: negotiated,
                fileSize: fileSize,
                maxRetries: maxRetries,
                phase: isReadable ? .awaitingDataAck : .failed,
                currentBlockNumber: 1,
                nextByteOffset: UInt64(chunk.count),
                bytesAcknowledged: 0,
                inFlightIsFinalBlock: isFinal,
                retryCount: 0,
                lastSentPacket: packet
            )
            return (transfer, packet)
        }
    }

    /// ERROR text when the file cannot be read to the size it had at the start.
    private static let readFailedMessage = "File read failed"

    /// Process an incoming client `ACK(blockNumber)` and return the next wire action.
    ///
    /// Implements:
    /// - RFC 2347 §2: `ACK(0)` acknowledges `OACK` and triggers transmission of `DATA(1)`.
    /// - RFC 1350 §6: `ACK(N)` advances to `DATA(N+1)`, terminating after the client ACKs a block
    ///   shorter than `blksize` (including a 0-byte block when `fileSize % blksize == 0`).
    /// - RFC 1123 §4.2.3.1: Duplicate ACKs (e.g. `blockNumber != currentBlockNumber`) are ignored
    ///   without retransmitting `DATA` to prevent Sorcerer's Apprentice packet storms.
    /// - 16-bit block number wraparound (`65535 &+ 1 == 0`) for transfers larger than `65535 * blksize`.
    public mutating func handleAck(
        blockNumber: UInt16,
        readChunk: (_ offset: UInt64, _ length: Int) -> Data
    ) -> TFTPTransferAction {
        switch phase {
        case .completed, .failed:
            return .ignore

        case .awaitingOackAck:
            // RFC 2347 §2: Client MUST acknowledge OACK with ACK(0).
            guard blockNumber == 0 else {
                return .ignore
            }
            return sendNextDataBlock(nextBlock: 1, readChunk: readChunk)

        case .awaitingDataAck:
            // RFC 1123 §4.2.3.1: Ignore duplicate/stale ACKs; only timeout triggers retransmission.
            guard blockNumber == currentBlockNumber else {
                return .ignore
            }

            bytesAcknowledged = nextByteOffset
            if inFlightIsFinalBlock {
                // Client confirmed receipt of the final (< blksize) DATA packet.
                phase = .completed
                return .completed
            }

            // Advance 16-bit block number with standard wraparound (65535 -> 0).
            let nextBlock = currentBlockNumber &+ 1
            return sendNextDataBlock(nextBlock: nextBlock, readChunk: readChunk)
        }
    }

    /// Handle a retransmission timer expiry for the current unacknowledged packet (RFC 1350 §6).
    public mutating func handleTimeout() -> TFTPTransferAction {
        guard phase == .awaitingOackAck || phase == .awaitingDataAck else {
            return .ignore
        }
        if retryCount >= maxRetries {
            phase = .failed
            return .aborted
        }
        retryCount += 1
        return .send(lastSentPacket)
    }

    /// Read the next slice at `nextByteOffset`, update state, and return `.send(DATA)`.
    private mutating func sendNextDataBlock(
        nextBlock: UInt16,
        readChunk: (_ offset: UInt64, _ length: Int) -> Data
    ) -> TFTPTransferAction {
        let remaining = nextByteOffset < fileSize ? (fileSize - nextByteOffset) : 0
        let length = Int(min(UInt64(negotiated.blockSize), remaining))
        // When remaining == 0 (exact multiple of blksize), RFC 1350 §6 requires a 0-byte final DATA block.
        let payload = length > 0 ? readChunk(nextByteOffset, length) : Data()
        // A short DATA block means end of file (RFC 1350 §2), so sending what a failed read
        // returned would leave the client with a truncated file that looks complete.
        guard payload.count == length else {
            phase = .failed
            return .sendError(.notDefined, Self.readFailedMessage)
        }
        let packet = TFTPPacket.data(blockNumber: nextBlock, payload: payload)

        phase = .awaitingDataAck
        currentBlockNumber = nextBlock
        nextByteOffset += UInt64(payload.count)
        inFlightIsFinalBlock = payload.count < negotiated.blockSize
        retryCount = 0
        lastSentPacket = packet
        return .send(packet)
    }
}

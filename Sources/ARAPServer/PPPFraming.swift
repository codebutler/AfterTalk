// PPPFraming.swift
// ARAPServer
//
// Pure-Swift, WASI-safe Point-to-Point Protocol (PPP) HDLC-like asynchronous
// framing, 16-bit CCITT FCS, byte-stuffing / ACCM transparency, and Dial-In
// protocol auto-detection (`ARAP` vs `PPP`) for serial & TCP modem links.
//
// Authoritative Specifications:
// - IETF RFC 1662 ("PPP in HDLC-like Framing"), §§3–4, §7.1, Appendix C.2:
//   - Flag Sequence `0x7E`, Control Escape `0x7D`, Escape XOR mask `0x20`.
//   - Standard Address `0xFF` (All-Stations) and Control `0x03` (UI).
//   - 16-bit CCITT FCS (`x^16 + x^12 + x^5 + 1`, reflected polynomial `0x8408`,
//     initial value `0xFFFF`, transmitted complement LSB-first, good final
//     remainder `0xF0B8`).
//   - Async-Control-Character-Map (ACCM): defaults to `0xFFFF_FFFF` (all
//     control characters `0x00...0x1F` escaped); LCP frames (`0xC021`) MUST
//     ALWAYS escape `0x00...0x1F` regardless of negotiated ACCM (§7.1).
// - IETF RFC 1661 ("The Point-to-Point Protocol (PPP)"), §§2, 6.5 (PFC), 6.6 (ACFC).
// - Apple Open Transport Remote Access 3.1.3 (`OTLib_AR2.pef` `FUN_100004f4`):
//   Apple proprietary `AR2` framing starts with `0x01 0x1B 0x02` (`SOH ESC STX`);
//   standard ITU-T V.42 Annex A MNP4 starts with `0x16 0x10 0x02` (`SYN DLE STX`).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - PPP Framing & Protocol Constants (RFC 1661 / RFC 1662)

/// Wire constants for PPP async HDLC-like framing and standard protocol numbers
/// per RFC 1662 (§3–§4, §7.1, Appendix C.2), RFC 1661 (§2), RFC 1332, RFC 1334,
/// RFC 1877, and RFC 1994.
public enum PPPConstants {
    /// RFC 1662 §3.1: Flag Sequence (`0x7E`) delimiting the start and end of every HDLC-like frame.
    public static let flagSequence: UInt8 = 0x7E

    /// RFC 1662 §4.2: Control Escape octet (`0x7D`) introducing a byte-stuffed octet.
    public static let controlEscape: UInt8 = 0x7D

    /// RFC 1662 §4.2: Bit 5 XOR mask (`0x20`) applied to escaped octets following `0x7D`.
    public static let escapeXORMask: UInt8 = 0x20

    /// RFC 1662 §3.1: HDLC All-Stations Address octet (`0xFF`).
    public static let allStationsAddress: UInt8 = 0xFF

    /// RFC 1662 §3.1: HDLC Unnumbered Information (UI) Control octet (`0x03`).
    public static let unnumberedInformationControl: UInt8 = 0x03

    /// RFC 1662 §7.1: Default 32-bit Async-Control-Character-Map escaping all ASCII
    /// control octets `0x00...0x1F` before LCP completes (and always for LCP frames).
    public static let defaultACCM: UInt32 = 0xFFFF_FFFF

    /// RFC 1662 Appendix C.2: Initial 16-bit FCS accumulator value (`0xFFFF`).
    public static let fcsInitialValue: UInt16 = 0xFFFF

    /// RFC 1662 Appendix C.2: Expected residual 16-bit FCS value (`0xF0B8`) after
    /// running the FCS over a valid frame body including its trailing 2-byte FCS.
    public static let fcsGoodRemainder: UInt16 = 0xF0B8

    /// RFC 1662 Appendix C.2: Reflected CCITT-16 polynomial (`0x8408` for $x^{16}+x^{12}+x^5+1$).
    public static let fcsPolynomialReflected: UInt16 = 0x8408

    /// RFC 1661 §6.1: Default Maximum-Receive-Unit (`1500` octets).
    public static let defaultMRU: UInt16 = 1500

    /// RFC 1661 §6.1: Minimum practical MRU enforced during negotiation.
    public static let minimumMRU: UInt16 = 576

    /// Maximum unstuffed frame buffer size (address + control + protocol + info + FCS)
    /// to bound memory usage against malformed or runaway serial streams.
    public static let maxFrameBufferLength: Int = 4096

    /// RFC 1661 §4.6: Default Restart Timer interval (3 seconds) for LCP/IPCP/CHAP retries.
    public static let restartTimerMilliseconds: Int = 3_000

    /// RFC 1661 §4.6: Default Max-Configure retries (`10`).
    public static let maxConfigureRetries: Int = 10

    /// RFC 1661 §4.6: Default Max-Terminate retries (`2`).
    public static let maxTerminateRetries: Int = 2
}

/// Well-known IANA PPP Protocol field values (RFC 1661 §2, ISO 3309 extension mechanism:
/// upper octet is even, lower octet is odd).
public enum PPPProtocol {
    /// RFC 1332 §2: Internet Protocol version 4 (IPv4) datagram (`0x0021`).
    public static let ipv4: UInt16 = 0x0021
    /// RFC 1332 §3: Internet Protocol Control Protocol (`0x8021`).
    public static let ipcp: UInt16 = 0x8021
    /// RFC 1378: AppleTalk Control Protocol (`0x8029`) — rejected via LCP Protocol-Reject.
    public static let atcp: UInt16 = 0x8029
    /// RFC 5072: IPv6 Control Protocol (`0x8057`) — rejected via LCP Protocol-Reject.
    public static let ipv6cp: UInt16 = 0x8057
    /// RFC 1962: Compression Control Protocol (`0x80FD`) — rejected via LCP Protocol-Reject.
    public static let ccp: UInt16 = 0x80FD
    /// RFC 1661 §5: Link Control Protocol (`0xC021`).
    public static let lcp: UInt16 = 0xC021
    /// RFC 1334 §2: Password Authentication Protocol (`0xC023`).
    public static let pap: UInt16 = 0xC023
    /// RFC 1994 §4: Challenge Handshake Authentication Protocol (`0xC223`).
    public static let chap: UInt16 = 0xC223
}

// MARK: - RFC 1662 Appendix C.2 16-bit CCITT FCS

/// Pure-Swift 16-bit CCITT Frame Check Sequence calculator per RFC 1662 Appendix C.2.
///
/// Uses the canonical 256-entry reflected lookup table for polynomial `0x8408`
/// ($x^{16} + x^{12} + x^5 + 1$). FCS is computed over the unstuffed Address, Control,
/// Protocol, and Information fields (excluding opening/closing `0x7E` flags).
public enum PPPFCS16 {
    /// Precomputed 256-entry lookup table matching RFC 1662 Appendix C.2 `fcstab`.
    private static let table: [UInt16] = {
        var tab = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var v = UInt16(i)
            for _ in 0..<8 {
                if (v & 1) != 0 {
                    v = (v >> 1) ^ PPPConstants.fcsPolynomialReflected
                } else {
                    v >>= 1
                }
            }
            tab[i] = v
        }
        return tab
    }()

    /// Update a running 16-bit FCS accumulator with a single unstuffed byte
    /// (RFC 1662 Appendix C.2 `pppfcs16`).
    @inline(__always)
    public static func update(_ fcs: UInt16, byte: UInt8) -> UInt16 {
        let index = Int((fcs ^ UInt16(byte)) & 0x00FF)
        return (fcs >> 8) ^ table[index]
    }

    /// Compute the running 16-bit FCS across `bytes` starting from `initial` (default `0xFFFF`).
    public static func runningFCS<S: Sequence>(_ bytes: S, initial: UInt16 = PPPConstants.fcsInitialValue) -> UInt16 where S.Element == UInt8 {
        var fcs = initial
        for b in bytes {
            fcs = update(fcs, byte: b)
        }
        return fcs
    }

    /// Compute the complemented 16-bit FCS value to append LSB-first to an outbound PPP frame
    /// (RFC 1662 Appendix C.2: `fcs ^= 0xFFFF`, wire bytes `[fcs & 0xFF, fcs >> 8]`).
    public static func transmitFCS<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        runningFCS(bytes) ^ 0xFFFF
    }

    /// Verify a complete unstuffed PPP frame including its trailing 2-byte FCS.
    ///
    /// Per RFC 1662 Appendix C.2, feeding the frame body AND its 2-byte LSB-first FCS
    /// through `runningFCS` MUST yield `0xF0B8` (`PPPConstants.fcsGoodRemainder`).
    public static func verify<S: Sequence>(_ frameWithFCS: S) -> Bool where S.Element == UInt8 {
        runningFCS(frameWithFCS) == PPPConstants.fcsGoodRemainder
    }
}

// MARK: - Decoded PPP Frame & Async HDLC-Like Framer (RFC 1662)

/// A decoded, FCS-verified PPP frame carrying its 16-bit protocol number and information payload
/// (RFC 1661 §2, RFC 1662 §3.1).
public struct PPPFrame: Equatable, Sendable {
    /// 16-bit PPP Protocol identifier (e.g. `0xC021` LCP, `0xC023` PAP, `0xC223` CHAP,
    /// `0x8021` IPCP, `0x0021` IPv4).
    public let protocolID: UInt16
    /// PPP Information field (excluding Address, Control, Protocol, and 2-byte FCS).
    public let information: Data

    public init(protocolID: UInt16, information: Data) {
        self.protocolID = protocolID
        self.information = information
    }
}

/// Stateful, WASI-safe RFC 1662 async HDLC-like framer and deframer for PPP links.
///
/// Handles:
/// - Flag synchronization (`0x7E`) including back-to-back flags and shared inter-frame flags.
/// - Control Escape byte stuffing (`0x7D`, `byte ^ 0x20`) and abort sequence (`0x7D 0x7E`, §4.2).
/// - Per-direction Async-Control-Character-Map (`txACCM` / `rxACCM`), with mandatory
///   full control-character escaping (`0xFFFF_FFFF`) on all LCP (`0xC021`) frames (§7.1).
/// - Optional Address-and-Control-Field-Compression (ACFC, RFC 1661 §6.6) and
///   Protocol-Field-Compression (PFC, RFC 1661 §6.5) for TX while always accepting both
///   compressed and uncompressed headers on RX.
/// - 16-bit CCITT FCS generation and strict verification (`0xF0B8`, Appendix C.2).
public struct PPPAsyncFramer: Sendable {
    /// Transmit ACCM requested by the peer (RFC 1662 §7.1). Defaults to `0xFFFF_FFFF`.
    public var txACCM: UInt32 = PPPConstants.defaultACCM
    /// Receive ACCM advertised to the peer (RFC 1662 §7.1). Defaults to `0x0000_0000`
    /// once LCP settles (initially `0xFFFF_FFFF` until LCP configures it).
    public var rxACCM: UInt32 = PPPConstants.defaultACCM
    /// Whether Protocol-Field-Compression (RFC 1661 §6.5) is active for outbound non-LCP frames.
    public var txProtocolCompression: Bool = false
    /// Whether Address-and-Control-Field-Compression (RFC 1661 §6.6) is active for outbound non-LCP frames.
    public var txAddressControlCompression: Bool = false

    /// Count of received frames discarded due to an invalid 16-bit FCS.
    public private(set) var badFCSCount: UInt64 = 0
    /// Count of received frames discarded due to `0x7D 0x7E` abort or buffer overflow.
    public private(set) var abortedFrameCount: UInt64 = 0

    private var inFrame: Bool = false
    private var escaped: Bool = false
    private var buffer: [UInt8] = []

    public init(
        txACCM: UInt32 = PPPConstants.defaultACCM,
        rxACCM: UInt32 = PPPConstants.defaultACCM,
        txProtocolCompression: Bool = false,
        txAddressControlCompression: Bool = false
    ) {
        self.txACCM = txACCM
        self.rxACCM = rxACCM
        self.txProtocolCompression = txProtocolCompression
        self.txAddressControlCompression = txAddressControlCompression
        self.buffer.reserveCapacity(1600)
    }

    /// Reset internal RX reassembly state (e.g. on link restart) without altering ACCM settings.
    public mutating func resetReceiveState() {
        inFrame = false
        escaped = false
        buffer.removeAll(keepingCapacity: true)
    }

    /// Reset framing negotiation parameters back to RFC 1662 initial defaults (`ACCM = 0xFFFF_FFFF`).
    public mutating func resetToDefaults() {
        txACCM = PPPConstants.defaultACCM
        rxACCM = PPPConstants.defaultACCM
        txProtocolCompression = false
        txAddressControlCompression = false
        resetReceiveState()
    }

    /// Encode a PPP frame into an RFC 1662 async HDLC-like wire frame:
    /// `[0x7E] [stuffed( [0xFF, 0x03]? + protocol + information + FCS_LO + FCS_HI )] [0x7E]`.
    ///
    /// Per RFC 1662 §7.1 and RFC 1661 §§6.5–6.6:
    /// - All LCP (`0xC021`) frames MUST escape every control byte `0x00...0x1F` (`0xFFFF_FFFF`)
    ///   and MUST NOT apply ACFC or PFC.
    public func encodeFrame(protocolID: UInt16, information: Data) -> Data {
        let isLCP = (protocolID == PPPProtocol.lcp)
        // RFC 1662 §7.1: LCP frames MUST always use the default ACCM (0xFFFFFFFF).
        let effectiveACCM: UInt32 = isLCP ? PPPConstants.defaultACCM : txACCM
        let useACFC = !isLCP && txAddressControlCompression
        let usePFC = !isLCP && txProtocolCompression && protocolID < 0x0100 && (protocolID & 0x01) == 1

        var unstuffed: [UInt8] = []
        unstuffed.reserveCapacity(information.count + 6)

        if !useACFC {
            unstuffed.append(PPPConstants.allStationsAddress)
            unstuffed.append(PPPConstants.unnumberedInformationControl)
        }
        if usePFC {
            unstuffed.append(UInt8(protocolID & 0xFF))
        } else {
            unstuffed.append(UInt8((protocolID >> 8) & 0xFF))
            unstuffed.append(UInt8(protocolID & 0xFF))
        }
        unstuffed.append(contentsOf: information)

        // Append 16-bit CCITT FCS LSB-first (RFC 1662 Appendix C.2).
        let fcs = PPPFCS16.transmitFCS(unstuffed)
        unstuffed.append(UInt8(fcs & 0xFF))
        unstuffed.append(UInt8((fcs >> 8) & 0xFF))

        var wire = Data()
        wire.reserveCapacity(unstuffed.count + 16)
        wire.append(PPPConstants.flagSequence)
        for byte in unstuffed {
            if Self.needsEscape(byte, accm: effectiveACCM) {
                wire.append(PPPConstants.controlEscape)
                wire.append(byte ^ PPPConstants.escapeXORMask)
            } else {
                wire.append(byte)
            }
        }
        wire.append(PPPConstants.flagSequence)
        return wire
    }

    /// Convenience overload encoding a `PPPFrame`.
    public func encodeFrame(_ frame: PPPFrame) -> Data {
        encodeFrame(protocolID: frame.protocolID, information: frame.information)
    }

    /// Feed arbitrary incoming serial/TCP bytes and return all complete, FCS-verified `PPPFrame`s.
    ///
    /// Safe for 1-byte-at-a-time chunking, shared flags (`0x7E`), empty back-to-back flags,
    /// `0x7D 0x7E` frame aborts, and ACFC/PFC compressed peer frames (RFC 1662 §4.2).
    public mutating func feed(_ data: Data) -> [PPPFrame] {
        var frames: [PPPFrame] = []
        for byte in data {
            if byte == PPPConstants.flagSequence {
                if escaped {
                    // RFC 1662 §4.2: Control Escape followed immediately by Flag (`0x7D 0x7E`)
                    // is a silent frame abort; discard partial frame and remain synchronized.
                    abortedFrameCount &+= 1
                    escaped = false
                    buffer.removeAll(keepingCapacity: true)
                    inFrame = true
                    continue
                }
                if inFrame && !buffer.isEmpty {
                    if let decoded = decodeCompletedBuffer() {
                        frames.append(decoded)
                    }
                    buffer.removeAll(keepingCapacity: true)
                }
                // Flag both closes any previous frame and opens the next frame (RFC 1662 §3.1).
                inFrame = true
                escaped = false
                continue
            }

            guard inFrame else {
                // Discard inter-frame line noise until the first 0x7E flag arrives.
                continue
            }

            if escaped {
                escaped = false
                appendUnstuffed(byte ^ PPPConstants.escapeXORMask)
                continue
            }

            if byte == PPPConstants.controlEscape {
                escaped = true
                continue
            }

            // RFC 1662 §4.2: Any unescaped octet < 0x20 flagged in rxACCM is discarded
            // without affecting the FCS (protects against software XON/XOFF injection).
            if byte < 0x20 && ((rxACCM & (UInt32(1) << UInt32(byte))) != 0) {
                continue
            }

            appendUnstuffed(byte)
        }
        return frames
    }

    private mutating func appendUnstuffed(_ byte: UInt8) {
        if buffer.count >= PPPConstants.maxFrameBufferLength {
            // Guard against runaway frame without closing 0x7E flag.
            abortedFrameCount &+= 1
            buffer.removeAll(keepingCapacity: true)
            inFrame = false
            escaped = false
            return
        }
        buffer.append(byte)
    }

    private mutating func decodeCompletedBuffer() -> PPPFrame? {
        // Minimum valid frame: 1-byte compressed protocol + 2-byte FCS = 3 bytes.
        guard buffer.count >= 3 else {
            return nil
        }

        // Verify 16-bit CCITT FCS over the entire unstuffed frame (RFC 1662 Appendix C.2).
        guard PPPFCS16.verify(buffer) else {
            badFCSCount &+= 1
            return nil
        }

        let payloadEnd = buffer.count - 2
        var offset = 0

        // RFC 1661 §6.6: Always accept both uncompressed (`0xFF 0x03`) and ACFC-compressed frames.
        if payloadEnd - offset >= 2,
           buffer[offset] == PPPConstants.allStationsAddress,
           buffer[offset + 1] == PPPConstants.unnumberedInformationControl {
            offset += 2
        }

        guard offset < payloadEnd else {
            return nil
        }

        // RFC 1661 §2: Protocol field uses ISO 3309 extension bit (LSB == 1 terminates field).
        let protocolID: UInt16
        if (buffer[offset] & 0x01) != 0 {
            // 1-byte compressed protocol (PFC, RFC 1661 §6.5).
            protocolID = UInt16(buffer[offset])
            offset += 1
        } else {
            guard offset + 2 <= payloadEnd else {
                return nil
            }
            let hi = buffer[offset]
            let lo = buffer[offset + 1]
            // Valid 2-byte PPP protocol MUST have odd lower octet (RFC 1661 §2).
            guard (lo & 0x01) != 0 else {
                return nil
            }
            protocolID = (UInt16(hi) << 8) | UInt16(lo)
            offset += 2
        }

        let info = Data(buffer[offset..<payloadEnd])
        return PPPFrame(protocolID: protocolID, information: info)
    }

    @inline(__always)
    private static func needsEscape(_ byte: UInt8, accm: UInt32) -> Bool {
        if byte == PPPConstants.flagSequence || byte == PPPConstants.controlEscape {
            return true
        }
        if byte < 0x20 {
            return (accm & (UInt32(1) << UInt32(byte))) != 0
        }
        return false
    }
}

// MARK: - Dial-In Protocol Mode & Framing Auto-Detector (`ARAP` vs `PPP`)

/// Active framing/network protocol negotiated for an individual dial-in session.
public enum DialInProtocol: String, Codable, CaseIterable, Equatable, Sendable {
    /// AppleTalk Remote Access Protocol (ARAP 1.0/2.0 over Apple `AR2` / MNP4).
    case arap = "ARAP"
    /// Point-to-Point Protocol (PPP RFC 1661/1662/1332 IPv4 over async HDLC).
    case ppp = "PPP"
}

/// Configured protocol handling mode for the Dial-In listener (`ARAPServer`).
public enum DialInProtocolMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Automatically detect ARAP (`0x01 0x1B 0x02` Apple AR2 or `0x16 0x10 0x02` MNP4)
    /// vs PPP (`0x7E` RFC 1662 flag) on each incoming dial-in call after Hayes `CONNECT`.
    case auto = "auto"
    /// Accept AppleTalk Remote Access Protocol (ARAP 1.0/2.0) sessions only.
    case arap = "arap"
    /// Accept Point-to-Point Protocol (PPP IPv4) sessions only.
    case ppp = "ppp"

    /// Human-readable label for Classic Mac Platinum UI dropdowns and CLI output.
    public var displayLabel: String {
        switch self {
        case .auto: return "Auto (ARAP & PPP)"
        case .arap: return "ARAP Only"
        case .ppp: return "PPP Only"
        }
    }

    /// Parse a CLI or MCP string token (`"auto"`, `"arap"`, `"ppp"`) case-insensitively.
    public static func parse(_ raw: String) -> DialInProtocolMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto", "both", "arap+ppp", "ppp+arap":
            return .auto
        case "arap", "arap-only", "arap_only":
            return .arap
        case "ppp", "ppp-only", "ppp_only":
            return .ppp
        default:
            return nil
        }
    }
}

/// Deterministic byte-stream protocol detector used in `DialInProtocolMode.auto`
/// immediately after Hayes `CONNECT` (or in direct null-modem mode).
///
/// Inspects incoming bytes without regexes and cleanly distinguishes:
/// - **PPP** (RFC 1662 §3.1): `0x7E` async HDLC Flag Sequence.
/// - **ARAP (Apple `OTLib$AR2`)**: `0x01 0x1B 0x02` (`SOH ESC STX`, `OTLib_AR2.pef` `FUN_100004f4`).
/// - **ARAP (ITU-T V.42 Annex A MNP4)**: `0x16 0x10 0x02` (`SYN DLE STX`).
///
/// Preserves the exact trigger signature bytes plus any trailing bytes in `replayBytes`
/// so the chosen protocol session (`ARAPSession` or `PPPSession`) receives the intact
/// first frame without losing a single octet.
public struct DialInProtocolDetector: Sendable {
    /// Result emitted once the incoming framing protocol has been unambiguously identified.
    public struct Detection: Equatable, Sendable {
        /// Detected dial-in protocol (`.arap` or `.ppp`).
        public let protocolKind: DialInProtocol
        /// Buffered bytes beginning at the detected frame delimiter to replay into the session.
        public let replayBytes: Data

        public init(protocolKind: DialInProtocol, replayBytes: Data) {
            self.protocolKind = protocolKind
            self.replayBytes = replayBytes
        }
    }

    /// Standard ITU-T V.42 Annex A MNP4 start delimiter bytes (`SYN DLE STX` = `0x16 0x10 0x02`).
    public static let standardMNP4SYN: UInt8 = 0x16
    public static let standardMNP4DLE: UInt8 = 0x10
    public static let standardMNP4STX: UInt8 = 0x02

    private enum PrefixMatch {
        case none
        case appleAR2([UInt8])
        case standardMNP4([UInt8])
    }

    private var match: PrefixMatch = .none

    public init() {}

    /// Reset detector state for a new incoming dial-in call.
    public mutating func reset() {
        match = .none
    }

    /// Feed incoming post-carrier bytes. Returns a `Detection` as soon as a valid PPP or
    /// ARAP framing signature is observed, or `nil` if more bytes are needed.
    public mutating func feed(_ data: Data) -> Detection? {
        let bytes = Array(data)
        for i in 0..<bytes.count {
            let b = bytes[i]

            // Immediate RFC 1662 PPP Flag Sequence (`0x7E`): unambiguous start of PPP LCP frame.
            if b == PPPConstants.flagSequence {
                match = .none
                return Detection(protocolKind: .ppp, replayBytes: Data(bytes[i...]))
            }

            switch match {
            case .none:
                if b == MNP4Constants.soh {
                    match = .appleAR2([b])
                } else if b == Self.standardMNP4SYN {
                    match = .standardMNP4([b])
                }
                // Any other leading line noise (CR/LF/NUL/modem garbage) is ignored while syncing.

            case .appleAR2(var prefix):
                if prefix.count == 1 {
                    if b == MNP4Constants.esc {
                        prefix.append(b)
                        match = .appleAR2(prefix)
                    } else if b == MNP4Constants.soh {
                        // Extra leading SOH sync byte.
                        match = .appleAR2([b])
                    } else if b == Self.standardMNP4SYN {
                        match = .standardMNP4([b])
                    } else {
                        match = .none
                    }
                } else if prefix.count == 2 {
                    if b == MNP4Constants.stx {
                        prefix.append(b)
                        var replay = Data(prefix)
                        if i + 1 < bytes.count {
                            replay.append(contentsOf: bytes[(i + 1)...])
                        }
                        match = .none
                        return Detection(protocolKind: .arap, replayBytes: replay)
                    } else if b == MNP4Constants.soh {
                        match = .appleAR2([b])
                    } else if b == Self.standardMNP4SYN {
                        match = .standardMNP4([b])
                    } else {
                        match = .none
                    }
                }

            case .standardMNP4(var prefix):
                if prefix.count == 1 {
                    if b == Self.standardMNP4DLE {
                        prefix.append(b)
                        match = .standardMNP4(prefix)
                    } else if b == Self.standardMNP4SYN {
                        match = .standardMNP4([b])
                    } else if b == MNP4Constants.soh {
                        match = .appleAR2([b])
                    } else {
                        match = .none
                    }
                } else if prefix.count == 2 {
                    if b == Self.standardMNP4STX {
                        prefix.append(b)
                        var replay = Data(prefix)
                        if i + 1 < bytes.count {
                            replay.append(contentsOf: bytes[(i + 1)...])
                        }
                        match = .none
                        return Detection(protocolKind: .arap, replayBytes: replay)
                    } else if b == Self.standardMNP4SYN {
                        match = .standardMNP4([b])
                    } else if b == MNP4Constants.soh {
                        match = .appleAR2([b])
                    } else {
                        match = .none
                    }
                }
            }
        }
        return nil
    }
}

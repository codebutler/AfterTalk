// ANAAudioCodec.swift
// AppleNetworkAssistant
//
// Pure-Swift, WASI-safe, `.strictMemorySafety()` compliant audio wire codecs, MACE 3:1 / 6:1
// encoder & decoder, PCM resampler, tone/chime synthesizer, and RIFF WAVE (`.wav`) reader/writer
// for authentic Apple Network Assistant (ANA 4.0) Audio Announce and Two-Way Voice Talk.
//
// Authoritative reverse-engineered binary specifications (`docs/reverse-engineering/01-ana-ard.md` §6.3):
// - Classic ANA 4.0.3 Client (`Network Assistant Startup.bin`, resource `PROc 1001`, 28,686 B,
//   SHA-256 `dd6781b2598d4f84c5f4fab92a56bdba2b83cac803eebf8a984d383f4f9e3216`):
//   - `FUN_00006d96 @ 0x6d96`: registers opcode `0x0032` (`flags = 1`) and `0x0033` (`flags = 2`).
//   - `FUN_00004936 @ 0x4936`: 516-byte (`0x0204`) opcode `0x0032` Audio Control handler.
//   - `FUN_000045dc @ 0x45dc`: Audio state machine (`1`=receive, `2`=talk, `3`=send, `4`=stop, `8`=query).
//   - `FUN_00004f42 @ 0x4f42`: `SndNewChannel` (`initMono|initNoInterp` + `initMACE3`/`initMACE6`) + `SoundHeader`/`CmpSoundHeader`.
//   - `FUN_00004bf2 @ 0x4bf2`: Opcode `0x0033` raw audio packet playback & `NetAddress` source filter (`FUN_0000614e`).
//   - `FUN_0000587c @ 0x587c` & `FUN_00005cee @ 0x5cee`: `Comp3to1`/`Comp6to1` compression & `<= 512` B `0x0033` chunking.
// - Classic ANA 4.0.1 Admin (`Network_Assistant.pef`, SHA-256 `a34f32bc46250c44ccf40fe1eb20e7e1a104a6784f7f4f10255632be7556a3bd`):
//   - `FUN_1000850c @ 0x1000850c`: populates `+0x02` sampleRate (`0x56EE8BA3`), `+0x06` sampleSize (`8`),
//     `+0x08` compressionID (`0`/`3`/`4`), and `+0x0A` 4CC (`'NONE'`/`'MAC3'`/`'MAC6'`).
//   - `FUN_100082bc @ 0x100082bc`: sends 516-byte `0x0032` Stop (`command = 4`).
// - Supporting Apple & Industry Specifications:
//   - *Inside Macintosh: Sound* (Apple Computer, 1994), Ch. 2 ("Sound Manager" — `SoundHeader`, `CmpSoundHeader`, MACE 3:1 / 6:1).
//   - Microsoft & IBM *Multimedia Programming Interface and Data Specifications 1.0* (1991) — RIFF WAVE PCM format.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Audio Protocol Constants

/// Authentic wire-level constants for Apple Network Assistant 4.0 Audio Announce & Two-Way Talk
/// (`Network Assistant Startup` v4.0.3 `PROc 1001`, `Network_Assistant.pef` `FUN_1000850c`).
public enum ANAAudioConstants {
    /// Mandatory exact byte length of opcode `0x0032` Audio Control packets (`0x0204` = `516` bytes).
    ///
    /// Verified in `PROc 1001` `FUN_00004936 @ 0x4956`: `cmpi.w #0x204, (0x18, A6); beq 0x4968` —
    /// packets of any other length are ignored by Classic Mac OS clients.
    public static let controlPacketSize: Int = 516

    /// Maximum raw audio payload bytes carried per opcode `0x0033` datagram (`0x0200` = `512` bytes).
    ///
    /// Verified in `PROc 1001` `FUN_00005cee @ 0x5d1c`: `cmpi.l #0x200, D4`. Fits cleanly inside a
    /// single AppleTalk DDP datagram (`512 + 4 = 516 <= 586` B) as well as UDP `3283`.
    public static let maxDataPayloadSize: Int = 512

    /// Maximum number of 10-byte `ANANetAddress` peer slots inside a 516-byte `0x0032` control packet
    /// (`(516 - 16) / 10 = 50`; matches ANA 4.0 Help `"as many as 50 workstations"`).
    public static let maxPeerAddresses: Int = 50

    /// Standard 22,050 Hz sample rate in Mac OS Sound Manager Unsigned Fixed 16.16 format (`rate22050hz`).
    ///
    /// Recognized natively without resampling by `PROc 1001` `FUN_0000543c @ 0x567a`.
    public static let sampleRate22050Fixed: UInt32 = 0x5622_0000

    /// Classic Macintosh 22,254.545 Hz sample rate in Unsigned Fixed 16.16 format (`rate22khz`).
    ///
    /// Written by ANA 4.0.1 Admin `FUN_1000850c @ 0x1000850c` and accepted without resampling by
    /// `PROc 1001` `FUN_0000543c @ 0x5682`.
    public static let sampleRate22254Fixed: UInt32 = 0x56EE_8BA3

    /// Standard 11,025 Hz sample rate in Unsigned Fixed 16.16 format (`rate11025hz`).
    public static let sampleRate11025Fixed: UInt32 = 0x2B11_0000

    /// Default uncompressed sample size in bits (`8`; `PROc 1001` `FUN_00004f42`, `FUN_1000850c`).
    public static let defaultSampleSizeBits: UInt16 = 8

    /// Client receive inactivity auto-teardown timeout (`0x708` = 1,800 ticks at 60 Hz = `30` seconds;
    /// `PROc 1001` `FUN_000045dc @ 0x48e0`).
    public static let clientInactivityTimeoutSeconds: Int = 30

    /// Convert a Mac OS Unsigned Fixed 16.16 sample rate (e.g. `0x56220000`) to Hertz.
    public static func sampleRateHz(fromFixed fixed: UInt32) -> Double {
        Double(fixed) / 65536.0
    }

    /// Convert a sample rate in Hertz to Mac OS Unsigned Fixed 16.16 format.
    public static func fixedSampleRate(fromHz hz: Double) -> UInt32 {
        let clamped = max(1000.0, min(65535.0, hz))
        return UInt32((clamped * 65536.0).rounded())
    }
}

// MARK: - Audio Compression & Control Command Enums

/// Authentic ANA 4.0 wire audio compression formats (`Network_Assistant.pef` `FUN_1000850c @ 0x1000850c`,
/// `PROc 1001` `FUN_00004f42 @ 0x50c0..0x518e`, `FUN_00004bf2 @ 0x4c6a..0x4d4c`, `FUN_0000587c @ 0x5a4a..0x5a84`).
public enum ANAAudioCompression: UInt16, Sendable, Equatable, Hashable, CaseIterable, CustomStringConvertible {
    /// Uncompressed 8-bit unsigned mono PCM (`compressionID = 0`, FourCC `'NONE'`, `0x80` = silence).
    ///
    /// Selected by ANA 4.0.1 Admin (`FUN_1000850c`) for Talk on Fast Ethernet for minimal latency.
    case pcm = 0
    /// Apple MACE 3:1 (`compressionID = 3`, FourCC `'MAC3'`, 2 bytes per 6 mono samples, `snthID = 11`).
    ///
    /// Selected by ANA 4.0.1 Admin (`FUN_1000850c`) for Announce on Ethernet/medium LANs.
    case mace3 = 3
    /// Apple MACE 6:1 (`compressionID = 4`, FourCC `'MAC6'`, 1 byte per 6 mono samples, `snthID = 13`).
    ///
    /// Selected by ANA 4.0.1 Admin (`FUN_1000850c`) for slow links.
    case mace6 = 4

    /// Big-endian 4-byte OSType (`compressionType` at offset `+0x0A..+0x0D` of opcode `0x0032`).
    public var fourCC: UInt32 {
        switch self {
        case .pcm: return 0x4E4F_4E45   // 'NONE'
        case .mace3: return 0x4D41_4333 // 'MAC3'
        case .mace6: return 0x4D41_4336 // 'MAC6'
        }
    }

    /// CLI / MCP short token (`"pcm"`, `"mace3"`, `"mace6"`).
    public var cliName: String {
        switch self {
        case .pcm: return "pcm"
        case .mace3: return "mace3"
        case .mace6: return "mace6"
        }
    }

    /// Parse a user-facing codec token (`"pcm"`, `"none"`, `"mace3"`, `"mac3"`, `"mace6"`, `"mac6"`).
    public static func parse(_ raw: String) -> ANAAudioCompression? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "pcm", "none", "raw", "8bit":
            return .pcm
        case "mace3", "mac3", "3:1", "3to1":
            return .mace3
        case "mace6", "mac6", "6:1", "6to1":
            return .mace6
        default:
            return nil
        }
    }

    /// Number of compressed bytes per atomic packet frame (`1` for PCM, `2` for MACE 3:1, `1` for MACE 6:1).
    public var bytesPerPacketFrame: Int {
        switch self {
        case .pcm: return 1
        case .mace3: return 2
        case .mace6: return 1
        }
    }

    /// Number of mono 8-bit samples decoded from each atomic packet frame (`1` for PCM, `6` for MACE 3:1/6:1).
    public var samplesPerPacketFrame: Int {
        switch self {
        case .pcm: return 1
        case .mace3: return 6
        case .mace6: return 6
        }
    }

    /// Recommended maximum `0x0033` payload size aligned to packet frame boundaries (`<= 512` bytes).
    public var alignedMaxPayloadBytes: Int {
        let raw = ANAAudioConstants.maxDataPayloadSize
        return (raw / bytesPerPacketFrame) * bytesPerPacketFrame
    }

    public var description: String {
        switch self {
        case .pcm: return "Uncompressed 8-bit PCM (NONE)"
        case .mace3: return "MACE 3:1 (MAC3)"
        case .mace6: return "MACE 6:1 (MAC6)"
        }
    }
}

/// Opcode `0x0032` Audio Control subcommand values (`PROc 1001` `FUN_00004936`, `FUN_000045dc`).
public enum ANAAudioCommand: UInt16, Sendable, Equatable, Hashable {
    /// Idle / no active audio session (`0`).
    case idle = 0
    /// Start Receive-Only Announce on workstation speaker (`1`; `FUN_000045dc` case 1).
    case startReceive = 1
    /// Start Two-Way Full-Duplex Voice Talk intercom (`2`; `FUN_000045dc` case 2).
    case startTalk = 2
    /// Start Send-Only Announce capture (`3`; `FUN_000045dc` case 3, used by local Admin extension).
    case startSend = 3
    /// Stop active Announce or Talk audio session (`4`; `FUN_000045dc` case 4, `Network_Assistant.pef` `FUN_100082bc`).
    case stop = 4
    /// Query current audio session state and active peer addresses (`8`; `FUN_00004936 @ 0x4982`).
    case queryStatus = 8
}

// MARK: - 516-Byte Opcode `0x0032` Audio Control Wire Struct

/// Exact 516-byte (`0x0204`) wire payload for NetCommander opcode `0x0032` Audio Control
/// (`PROc 1001` `FUN_00004936 @ 0x4936`, `FUN_000045dc @ 0x45dc`; `Network_Assistant.pef` `FUN_1000850c`).
///
/// Wire layout (516 bytes big-endian):
/// - `+0x00..+0x01`: `UInt16` BE `command` (`ANAAudioCommand`)
/// - `+0x02..+0x05`: `UInt32` BE `sampleRateFixed` (Mac OS Sound Manager Unsigned Fixed 16.16)
/// - `+0x06..+0x07`: `UInt16` BE `sampleSize` (`8`)
/// - `+0x08..+0x09`: `UInt16` BE `compressionID` (`0` = PCM, `3` = MACE 3:1, `4` = MACE 6:1)
/// - `+0x0A..+0x0D`: `UInt32` BE `compressionType` 4CC (`'NONE'`, `'MAC3'`, `'MAC6'`)
/// - `+0x0E..+0x0F`: `UInt16` BE `addressCount` (`0...50`)
/// - `+0x10..+0x203`: up to 50 × 10-byte `ANANetAddress` entries (`500` bytes)
public struct ANAAudioControlPacket: Sendable, Equatable {
    /// Control subcommand (`1`=startReceive, `2`=startTalk, `3`=startSend, `4`=stop, `8`=queryStatus).
    public let command: ANAAudioCommand
    /// Unsigned Fixed 16.16 sample rate (`0x56220000` = 22,050 Hz, `0x56EE8BA3` = 22,254.545 Hz).
    public let sampleRateFixed: UInt32
    /// Uncompressed sample size in bits (normally `8`).
    public let sampleSize: UInt16
    /// Compression format (`0` = PCM, `3` = MACE 3:1, `4` = MACE 6:1).
    public let compression: ANAAudioCompression
    /// Explicit 4CC compression type (normally `compression.fourCC`).
    public let compressionTypeFourCC: UInt32
    /// Peer `ANANetAddress` list (for `startReceive`/`startTalk`, `[0]` is Admin's own source `NetAddress`).
    public let addresses: [ANANetAddress]

    public init(
        command: ANAAudioCommand,
        sampleRateFixed: UInt32 = ANAAudioConstants.sampleRate22050Fixed,
        sampleSize: UInt16 = ANAAudioConstants.defaultSampleSizeBits,
        compression: ANAAudioCompression = .mace3,
        compressionTypeFourCC: UInt32? = nil,
        addresses: [ANANetAddress] = []
    ) {
        self.command = command
        self.sampleRateFixed = sampleRateFixed
        self.sampleSize = sampleSize
        self.compression = compression
        self.compressionTypeFourCC = compressionTypeFourCC ?? compression.fourCC
        self.addresses = Array(addresses.prefix(ANAAudioConstants.maxPeerAddresses))
    }

    /// Convenience factory for `command = 1` (Start Receive-Only Announce on remote Classic Mac).
    public static func startReceive(
        compression: ANAAudioCompression = .mace3,
        sampleRateFixed: UInt32 = ANAAudioConstants.sampleRate22050Fixed,
        senderAddresses: [ANANetAddress]
    ) -> ANAAudioControlPacket {
        ANAAudioControlPacket(
            command: .startReceive,
            sampleRateFixed: sampleRateFixed,
            sampleSize: ANAAudioConstants.defaultSampleSizeBits,
            compression: compression,
            addresses: Array(senderAddresses.prefix(2))
        )
    }

    /// Convenience factory for `command = 2` (Start Two-Way Full-Duplex Voice Talk).
    public static func startTalk(
        compression: ANAAudioCompression = .pcm,
        sampleRateFixed: UInt32 = ANAAudioConstants.sampleRate22050Fixed,
        adminAddress: ANANetAddress
    ) -> ANAAudioControlPacket {
        ANAAudioControlPacket(
            command: .startTalk,
            sampleRateFixed: sampleRateFixed,
            sampleSize: ANAAudioConstants.defaultSampleSizeBits,
            compression: compression,
            addresses: [adminAddress]
        )
    }

    /// Convenience factory for `command = 4` (Stop active audio session; `Network_Assistant.pef` `FUN_100082bc`).
    public static func stop() -> ANAAudioControlPacket {
        ANAAudioControlPacket(
            command: .stop,
            sampleRateFixed: 0,
            sampleSize: 0,
            compression: .pcm,
            compressionTypeFourCC: 0,
            addresses: []
        )
    }

    /// Convenience factory for `command = 8` (Query audio status; `PROc 1001` `FUN_00004936 @ 0x4982`).
    public static func queryStatus() -> ANAAudioControlPacket {
        ANAAudioControlPacket(
            command: .queryStatus,
            sampleRateFixed: 0,
            sampleSize: 0,
            compression: .pcm,
            compressionTypeFourCC: 0,
            addresses: []
        )
    }

    /// Sample rate in Hertz derived from `sampleRateFixed`.
    public var sampleRateHz: Double {
        ANAAudioConstants.sampleRateHz(fromFixed: sampleRateFixed)
    }

    /// Serialize into the exact 516-byte (`0x0204`) big-endian `0x0032` wire payload.
    public func encode() -> Data {
        var out = Data(repeating: 0, count: ANAAudioConstants.controlPacketSize)
        // +0x00..+0x01: command
        out[0] = UInt8((command.rawValue >> 8) & 0xFF)
        out[1] = UInt8(command.rawValue & 0xFF)
        // +0x02..+0x05: sampleRate (Unsigned Fixed 16.16)
        out[2] = UInt8((sampleRateFixed >> 24) & 0xFF)
        out[3] = UInt8((sampleRateFixed >> 16) & 0xFF)
        out[4] = UInt8((sampleRateFixed >> 8) & 0xFF)
        out[5] = UInt8(sampleRateFixed & 0xFF)
        // +0x06..+0x07: sampleSize (8)
        out[6] = UInt8((sampleSize >> 8) & 0xFF)
        out[7] = UInt8(sampleSize & 0xFF)
        // +0x08..+0x09: compressionID (0, 3, or 4)
        out[8] = UInt8((compression.rawValue >> 8) & 0xFF)
        out[9] = UInt8(compression.rawValue & 0xFF)
        // +0x0A..+0x0D: compressionType 4CC ('NONE', 'MAC3', 'MAC6')
        out[10] = UInt8((compressionTypeFourCC >> 24) & 0xFF)
        out[11] = UInt8((compressionTypeFourCC >> 16) & 0xFF)
        out[12] = UInt8((compressionTypeFourCC >> 8) & 0xFF)
        out[13] = UInt8(compressionTypeFourCC & 0xFF)
        // +0x0E..+0x0F: addressCount (0..50)
        let clampedAddrs = Array(addresses.prefix(ANAAudioConstants.maxPeerAddresses))
        let count = UInt16(clampedAddrs.count)
        out[14] = UInt8((count >> 8) & 0xFF)
        out[15] = UInt8(count & 0xFF)
        // +0x10..+0x203: up to 50 × 10-byte ANANetAddress entries
        for (idx, addr) in clampedAddrs.enumerated() {
            let encoded = addr.encode()
            let base = 16 + idx * ANANetAddress.wireSize
            out.replaceSubrange(base..<(base + ANANetAddress.wireSize), with: encoded)
        }
        return out
    }

    /// Decode a 516-byte (`0x0204`) `0x0032` Audio Control payload (request or `command == 8` reply).
    public static func decode(_ data: Data) throws -> ANAAudioControlPacket {
        guard data.count >= ANAAudioConstants.controlPacketSize else {
            throw ANAWireError.truncatedData(expected: ANAAudioConstants.controlPacketSize, available: data.count)
        }
        let s = data.startIndex
        let rawCmd = (UInt16(data[s]) << 8) | UInt16(data[s + 1])
        guard let cmd = ANAAudioCommand(rawValue: rawCmd) else {
            throw ANAWireError.invalidField("Unknown 0x32 audio control command \(rawCmd)")
        }
        let rate = (UInt32(data[s + 2]) << 24)
            | (UInt32(data[s + 3]) << 16)
            | (UInt32(data[s + 4]) << 8)
            | UInt32(data[s + 5])
        let sampleSize = (UInt16(data[s + 6]) << 8) | UInt16(data[s + 7])
        let rawComp = (UInt16(data[s + 8]) << 8) | UInt16(data[s + 9])
        let comp = ANAAudioCompression(rawValue: rawComp) ?? .pcm
        let fourCC = (UInt32(data[s + 10]) << 24)
            | (UInt32(data[s + 11]) << 16)
            | (UInt32(data[s + 12]) << 8)
            | UInt32(data[s + 13])
        let rawCount = Int((UInt16(data[s + 14]) << 8) | UInt16(data[s + 15]))
        let addrCount = min(rawCount, ANAAudioConstants.maxPeerAddresses)

        var addrs: [ANANetAddress] = []
        addrs.reserveCapacity(addrCount)
        // For cmd == 1/2/3/8 with addressCount == 0, still check slot 0 if non-empty (Classic client
        // copies slot 0 unconditionally in cmd=1/2 at FUN_000045dc @ 0x46b8 / 0x4734).
        let effectiveCount: Int
        if addrCount > 0 {
            effectiveCount = addrCount
        } else if (cmd == .startReceive || cmd == .startTalk), data[s + 16] != 0 {
            effectiveCount = data[s + 26] != 0 ? 2 : 1
        } else {
            effectiveCount = 0
        }
        for i in 0..<effectiveCount {
            let addr = try ANANetAddress.decode(from: data, at: 16 + i * ANANetAddress.wireSize)
            if addr != .empty {
                addrs.append(addr)
            }
        }
        return ANAAudioControlPacket(
            command: cmd,
            sampleRateFixed: rate,
            sampleSize: sampleSize,
            compression: comp,
            compressionTypeFourCC: fourCC,
            addresses: addrs
        )
    }
}

// MARK: - Pure-Swift Apple MACE 3:1 (`MAC3`) & MACE 6:1 (`MAC6`) + PCM Codec

/// Streaming mono audio encoder & decoder supporting all three authentic ANA 4.0 wire codecs:
/// - **Uncompressed 8-bit Unsigned Mono PCM (`NONE`)**
/// - **Apple MACE 3:1 (`MAC3`, `Comp3to1`/`Exp3to1`)**: 2 bytes per 6 mono samples
/// - **Apple MACE 6:1 (`MAC6`, `Comp6to1`/`Exp6to1`)**: 1 byte per 6 mono samples
///
/// Matches *Inside Macintosh: Sound* (1994) Ch. 2 ("MACE") and AfterTalk's binary-verified
/// `MacSoundDecoder` MACE tables (`docs/reverse-engineering/10-utilities-dcmp-media.md`).
/// Maintains continuous predictor state across consecutive `0x0033` packets just like Classic
/// Mac OS `PROc 1001` (`Comp3to1`/`Comp6to1` state buffer at `pbVar2 + 0x1540` and `SndChannel`
/// `initMACE3`/`initMACE6` state).
public struct ANAAudioCodecState: Sendable, Equatable {
    /// Adaptive quantization table index (`0...0x7FF`; `(index & 0x7F0) >> 4` selects row `0...127`).
    public var index: Int = 0
    /// Adaptive pole-filter scaling factor (used by MACE 6:1).
    public var factor: Int = 0
    /// Two-samples-ago predictor history (used by MACE 6:1 interpolation).
    public var prev2: Int = 0
    /// One-sample-ago predictor history (used by MACE 6:1 interpolation & sign correlation).
    public var previous: Int = 0
    /// Integrated leaky feedback level.
    public var level: Int = 0

    public init() {}

    /// Reset all predictor state variables to silence (initial state).
    public mutating func reset() {
        index = 0
        factor = 0
        prev2 = 0
        previous = 0
        level = 0
    }
}

/// Pure-Swift, WASI-safe encoder and decoder for ANA 4.0 wire audio streams (`NONE`, `MAC3`, `MAC6`).
public enum ANAAudioCodec {

    // MARK: Authentic Apple MACE Lookup Tables (*Inside Macintosh: Sound* Ch. 2)

    /// MACE 3-bit code index adaptation delta table (`MACEtab1`).
    private static let maceTab1: [Int] = [-13, 8, 76, 222, 222, 76, 8, -13]
    /// MACE 2-bit code index adaptation delta table (`MACEtab3`).
    private static let maceTab3: [Int] = [-18, 140, 140, -18]

    /// 128-row MACE 3-bit dequantization magnitude table (`MACEtab2`, 4 positive magnitudes per row;
    /// each 16-row octave doubles the previous octave, saturated at `32767`).
    private static let maceTab2: [[Int]] = {
        let base: [[Int]] = [
            [37, 116, 206, 330], [39, 121, 216, 346], [41, 127, 225, 361], [42, 132, 235, 377],
            [44, 137, 245, 392], [46, 144, 255, 409], [48, 150, 265, 425], [50, 156, 276, 442],
            [52, 163, 287, 460], [54, 169, 298, 478], [56, 176, 310, 497], [59, 183, 323, 517],
            [61, 190, 336, 538], [64, 198, 350, 560], [67, 206, 364, 583], [70, 215, 379, 607],
        ]
        var rows = base
        rows.reserveCapacity(128)
        for r in 16..<128 {
            let prev = rows[r - 16]
            rows.append(prev.map { min(32767, $0 * 2) })
        }
        return rows
    }()

    /// 128-row MACE 2-bit dequantization magnitude table (`MACEtab4`, 2 positive magnitudes per row).
    private static let maceTab4: [[Int]] = {
        let base: [[Int]] = [
            [64, 216], [67, 226], [70, 237], [73, 248],
            [77, 260], [80, 273], [84, 286], [88, 300],
            [93, 315], [97, 331], [102, 347], [107, 365],
            [113, 384], [118, 403], [124, 424], [131, 446],
        ]
        var rows = base
        rows.reserveCapacity(128)
        for r in 16..<128 {
            let prev = rows[r - 16]
            rows.append(prev.map { min(32767, $0 * 2) })
        }
        return rows
    }()

    /// Clips an accumulated MACE sample matching Apple's original binary decoder quirk (`< -32768 -> -32767`).
    private static func brokenClipInt16(_ n: Int) -> Int {
        if n > 32767 { return 32767 }
        if n < -32768 { return -32767 }
        return n
    }

    /// Replicates the high byte into the low byte (`QT_8S_2_16S`) matching Sound Manager 8-to-16 expansion.
    private static func qt8To16(_ x: Int) -> Int16 {
        let clamped = max(-32768, min(32767, x))
        let u = UInt16(bitPattern: Int16(clamped))
        let replicated = (u & 0xFF00) | ((u >> 8) & 0x00FF)
        return Int16(bitPattern: replicated)
    }

    /// Looks up the signed quantization delta for `val` and updates `state.index`.
    private static func readTable(_ state: inout ANAAudioCodecState, val: Int, is2Bit: Bool) -> Int {
        let row = (state.index & 0x7F0) >> 4
        let stride = is2Bit ? 2 : 4
        let table = is2Bit ? maceTab4 : maceTab2
        let stepTable = is2Bit ? maceTab3 : maceTab1

        let current: Int
        if val < stride {
            current = table[row][val]
        } else {
            current = -1 - table[row][2 * stride - val - 1]
        }

        state.index += stepTable[val] - (state.index >> 5)
        if state.index < 0 { state.index = 0 }
        if state.index > 0x7FF { state.index = 0x7FF }
        return current
    }

    /// Decodes one MACE 3:1 code into one 16-bit signed PCM sample (`Exp3to1`).
    private static func chomp3(_ state: inout ANAAudioCodecState, val: Int, is2Bit: Bool) -> Int16 {
        var current = readTable(&state, val: val, is2Bit: is2Bit)
        current = brokenClipInt16(current + state.level)
        state.level = current - (current >> 3)
        return qt8To16(current)
    }

    /// Decodes one MACE 6:1 code into two interpolated 16-bit signed PCM samples (`Exp6to1`).
    private static func chomp6(_ state: inout ANAAudioCodecState, val: Int, is2Bit: Bool) -> (Int16, Int16) {
        var current = readTable(&state, val: val, is2Bit: is2Bit)
        if (state.previous ^ current) >= 0 {
            state.factor = min(state.factor + 506, 32767)
        } else {
            if state.factor - 314 < -32768 {
                state.factor = -32767
            } else {
                state.factor -= 314
            }
        }
        current = brokenClipInt16(current + state.level)
        state.level = (current * state.factor) >> 15
        current >>= 1

        let out0 = qt8To16(state.previous + state.prev2 - ((state.prev2 - current) >> 2))
        let out1 = qt8To16(state.previous + current + ((state.prev2 - current) >> 2))
        state.prev2 = state.previous
        state.previous = current
        return (out0, out1)
    }

    /// Closed-loop MACE 3:1 code search (`Comp3to1`): picks the 3-bit (`0..7`) or 2-bit (`0..3`)
    /// code whose reconstructed `chomp3` output minimizes absolute error vs `target16`.
    private static func quantizeMACE3(_ state: inout ANAAudioCodecState, target16: Int, is2Bit: Bool) -> Int {
        let codeCount = is2Bit ? 4 : 8
        var bestCode = 0
        var bestErr = Int.max
        var bestState = state

        for code in 0..<codeCount {
            var candidate = state
            let decoded = Int(chomp3(&candidate, val: code, is2Bit: is2Bit))
            let err = abs(decoded - target16)
            if err < bestErr {
                bestErr = err
                bestCode = code
                bestState = candidate
            }
        }
        state = bestState
        return bestCode
    }

    /// Closed-loop MACE 6:1 code search (`Comp6to1`): picks the 3-bit (`0..7`) or 2-bit (`0..3`)
    /// code whose reconstructed pair `(out0, out1)` and updated predictor `previous` minimize
    /// weighted squared error against the target sample pair `(t0, t1)`.
    private static func quantizeMACE6(_ state: inout ANAAudioCodecState, target0: Int, target1: Int, is2Bit: Bool) -> Int {
        let codeCount = is2Bit ? 4 : 8
        var bestCode = 0
        var bestErr = Int64.max
        var bestState = state

        // In chomp6, `current` is shifted right by 1 before storage, and `out0`/`out1` are
        // synthesized around `previous + prev2` and `previous + current`; targeting the
        // average of (target0, target1) for `2 * current` keeps the predictor locked on the
        // waveform envelope across consecutive frames without oscillating!
        let targetMid = (target0 + target1) / 2
        for code in 0..<codeCount {
            var candidate = state
            let (s0, s1) = chomp6(&candidate, val: code, is2Bit: is2Bit)
            let d0 = Int64(Int(s0) - target0)
            let d1 = Int64(Int(s1) - target1)
            let dp = Int64((candidate.previous << 1) - targetMid)
            let err = d0 * d0 + d1 * d1 + (dp * dp) / 2
            if err < bestErr {
                bestErr = err
                bestCode = code
                bestState = candidate
            }
        }
        state = bestState
        return bestCode
    }

    // MARK: Public Streaming Encode & Decode APIs

    /// Encode normalized mono floating-point samples (`-1.0...1.0`) into ANA 4.0 wire payload bytes
    /// using the selected compression mode (`NONE`, `MAC3`, or `MAC6`).
    ///
    /// - For `mace3` and `mace6`, input length is padded to a multiple of `6` samples with silence (`0.0`)
    ///   so complete atomic MACE frames are always emitted (`2` B per 6 samples for MACE 3:1, `1` B per 6 samples for MACE 6:1).
    public static func encode(
        monoFloat samples: [Float],
        compression: ANAAudioCompression,
        state: inout ANAAudioCodecState
    ) -> Data {
        guard !samples.isEmpty else { return Data() }
        switch compression {
        case .pcm:
            var out = Data(count: samples.count)
            for i in 0..<samples.count {
                out[i] = floatToUnsigned8(samples[i])
            }
            return out

        case .mace3:
            let frameCount = (samples.count + 5) / 6
            var out = Data(count: frameCount * 2)
            for f in 0..<frameCount {
                let base = f * 6
                let t0 = floatToSigned16Int(base < samples.count ? samples[base] : 0)
                let t1 = floatToSigned16Int(base + 1 < samples.count ? samples[base + 1] : 0)
                let t2 = floatToSigned16Int(base + 2 < samples.count ? samples[base + 2] : 0)
                let t3 = floatToSigned16Int(base + 3 < samples.count ? samples[base + 3] : 0)
                let t4 = floatToSigned16Int(base + 4 < samples.count ? samples[base + 4] : 0)
                let t5 = floatToSigned16Int(base + 5 < samples.count ? samples[base + 5] : 0)

                let c0 = quantizeMACE3(&state, target16: t0, is2Bit: false)
                let c1 = quantizeMACE3(&state, target16: t1, is2Bit: true)
                let c2 = quantizeMACE3(&state, target16: t2, is2Bit: false)
                let c3 = quantizeMACE3(&state, target16: t3, is2Bit: false)
                let c4 = quantizeMACE3(&state, target16: t4, is2Bit: true)
                let c5 = quantizeMACE3(&state, target16: t5, is2Bit: false)

                out[f * 2] = UInt8(((c0 & 7) << 5) | ((c1 & 3) << 3) | (c2 & 7))
                out[f * 2 + 1] = UInt8(((c3 & 7) << 5) | ((c4 & 3) << 3) | (c5 & 7))
            }
            return out

        case .mace6:
            let frameCount = (samples.count + 5) / 6
            var out = Data(count: frameCount)
            for f in 0..<frameCount {
                let base = f * 6
                let t0 = floatToSigned16Int(base < samples.count ? samples[base] : 0)
                let t1 = floatToSigned16Int(base + 1 < samples.count ? samples[base + 1] : 0)
                let t2 = floatToSigned16Int(base + 2 < samples.count ? samples[base + 2] : 0)
                let t3 = floatToSigned16Int(base + 3 < samples.count ? samples[base + 3] : 0)
                let t4 = floatToSigned16Int(base + 4 < samples.count ? samples[base + 4] : 0)
                let t5 = floatToSigned16Int(base + 5 < samples.count ? samples[base + 5] : 0)

                let c0 = quantizeMACE6(&state, target0: t0, target1: t1, is2Bit: false)
                let c1 = quantizeMACE6(&state, target0: t2, target1: t3, is2Bit: true)
                let c2 = quantizeMACE6(&state, target0: t4, target1: t5, is2Bit: false)

                out[f] = UInt8(((c0 & 7) << 5) | ((c1 & 3) << 3) | (c2 & 7))
            }
            return out
        }
    }

    /// Decode an opcode `0x0033` raw audio payload into normalized mono floating-point samples (`-1.0...1.0`)
    /// using the active compression mode (`NONE`, `MAC3`, or `MAC6`).
    public static func decodeToMonoFloat(
        _ payload: Data,
        compression: ANAAudioCompression,
        state: inout ANAAudioCodecState
    ) -> [Float] {
        guard !payload.isEmpty else { return [] }
        let s = payload.startIndex
        switch compression {
        case .pcm:
            var out = [Float](repeating: 0, count: payload.count)
            for i in 0..<payload.count {
                out[i] = (Float(Int(payload[s + i]) - 128)) / 128.0
            }
            return out

        case .mace3:
            let frames = payload.count / 2
            var out = [Float](repeating: 0, count: frames * 6)
            for f in 0..<frames {
                let b0 = Int(payload[s + f * 2])
                let b1 = Int(payload[s + f * 2 + 1])
                let base = f * 6
                out[base + 0] = Float(chomp3(&state, val: (b0 >> 5) & 7, is2Bit: false)) / 32768.0
                out[base + 1] = Float(chomp3(&state, val: (b0 >> 3) & 3, is2Bit: true)) / 32768.0
                out[base + 2] = Float(chomp3(&state, val: b0 & 7, is2Bit: false)) / 32768.0
                out[base + 3] = Float(chomp3(&state, val: (b1 >> 5) & 7, is2Bit: false)) / 32768.0
                out[base + 4] = Float(chomp3(&state, val: (b1 >> 3) & 3, is2Bit: true)) / 32768.0
                out[base + 5] = Float(chomp3(&state, val: b1 & 7, is2Bit: false)) / 32768.0
            }
            return out

        case .mace6:
            let frames = payload.count
            var out = [Float](repeating: 0, count: frames * 6)
            for f in 0..<frames {
                let b = Int(payload[s + f])
                let base = f * 6
                let (s0, s1) = chomp6(&state, val: (b >> 5) & 7, is2Bit: false)
                let (s2, s3) = chomp6(&state, val: (b >> 3) & 3, is2Bit: true)
                let (s4, s5) = chomp6(&state, val: b & 7, is2Bit: false)
                out[base + 0] = Float(s0) / 32768.0
                out[base + 1] = Float(s1) / 32768.0
                out[base + 2] = Float(s2) / 32768.0
                out[base + 3] = Float(s3) / 32768.0
                out[base + 4] = Float(s4) / 32768.0
                out[base + 5] = Float(s5) / 32768.0
            }
            return out
        }
    }

    /// Split an encoded wire byte stream into datagram-sized chunks (`<= 512` B) aligned to
    /// `compression.bytesPerPacketFrame` so every `0x0033` datagram carries whole frames.
    public static func chunkEncodedAudio(
        _ encoded: Data,
        compression: ANAAudioCompression,
        maxChunkBytes: Int = ANAAudioConstants.maxDataPayloadSize
    ) -> [Data] {
        guard !encoded.isEmpty else { return [] }
        let stride = compression.bytesPerPacketFrame
        let clamped = max(stride, min(maxChunkBytes, ANAAudioConstants.maxDataPayloadSize))
        let alignedMax = (clamped / stride) * stride
        var chunks: [Data] = []
        chunks.reserveCapacity((encoded.count + alignedMax - 1) / alignedMax)
        var offset = 0
        while offset < encoded.count {
            let remaining = encoded.count - offset
            let take = min(alignedMax, remaining)
            let start = encoded.startIndex + offset
            chunks.append(Data(encoded[start..<(start + take)]))
            offset += take
        }
        return chunks
    }

    // MARK: Sample Conversion, Resampling, Metering & Synthesis (100% WASI-Safe)

    /// Convert a normalized float sample (`-1.0...1.0`) to Classic Mac 8-bit unsigned PCM (`0x80` = silence).
    @inline(__always)
    public static func floatToUnsigned8(_ sample: Float) -> UInt8 {
        let clamped = max(-1.0, min(1.0, sample))
        let scaled = Int((clamped * 127.0).rounded()) + 128
        return UInt8(max(0, min(255, scaled)))
    }

    /// Convert a normalized float sample (`-1.0...1.0`) to a signed 16-bit integer (`-32768...32767`).
    @inline(__always)
    public static func floatToSigned16Int(_ sample: Float) -> Int {
        let clamped = max(-1.0, min(1.0, sample))
        return max(-32768, min(32767, Int((clamped * 32767.0).rounded())))
    }

    /// Resample mono floating-point audio from `fromRate` Hz to `toRate` Hz using linear interpolation.
    public static func resampleMono(
        _ samples: [Float],
        fromRate: Double,
        toRate: Double
    ) -> [Float] {
        guard !samples.isEmpty, fromRate > 0, toRate > 0 else { return [] }
        if abs(fromRate - toRate) < 0.5 {
            return samples
        }
        let ratio = fromRate / toRate
        let outCount = max(1, Int((Double(samples.count) / ratio).rounded()))
        var out = [Float](repeating: 0, count: outCount)
        let lastIdx = samples.count - 1
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let idx0 = min(lastIdx, Int(srcPos))
            let idx1 = min(lastIdx, idx0 + 1)
            let frac = Float(srcPos - Double(idx0))
            out[i] = samples[idx0] + (samples[idx1] - samples[idx0]) * frac
        }
        return out
    }

    /// Compute normalized RMS audio level in `0.0...1.0` for GUI VU / level meters.
    public static func computeRMSLevel(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        let rms = pureSqrt(sumSq / Double(samples.count))
        return Float(min(1.0, max(0.0, rms * 1.41421356)))
    }

    /// Synthesize a clean sine wave tone with smooth 10 ms fade-in/fade-out ramps (no clicks).
    public static func synthesizeTone(
        frequencyHz: Double = 880.0,
        durationSeconds: Double = 0.75,
        sampleRateHz: Double = 22050.0,
        amplitude: Float = 0.65
    ) -> [Float] {
        let count = max(1, Int((max(0.02, durationSeconds) * sampleRateHz).rounded()))
        let fadeSamples = min(count / 4, Int(sampleRateHz * 0.01))
        let amp = Double(max(0.0, min(1.0, amplitude)))
        var out = [Float](repeating: 0, count: count)
        let twoPi = 6.283185307179586
        let phaseInc = twoPi * frequencyHz / sampleRateHz
        for i in 0..<count {
            var env = 1.0
            if fadeSamples > 0 {
                if i < fadeSamples {
                    env = Double(i) / Double(fadeSamples)
                } else if i >= count - fadeSamples {
                    env = Double(count - 1 - i) / Double(fadeSamples)
                }
            }
            out[i] = Float(pureSin(Double(i) * phaseInc) * amp * env)
        }
        return out
    }

    /// Synthesize a pleasant Classic Mac two-note attention chime (E5 → A5) for quick announcements.
    public static func synthesizeChime(
        sampleRateHz: Double = 22050.0,
        amplitude: Float = 0.65
    ) -> [Float] {
        let note1 = synthesizeTone(frequencyHz: 659.25, durationSeconds: 0.22, sampleRateHz: sampleRateHz, amplitude: amplitude)
        let gap = [Float](repeating: 0, count: Int(sampleRateHz * 0.04))
        let note2 = synthesizeTone(frequencyHz: 880.00, durationSeconds: 0.42, sampleRateHz: sampleRateHz, amplitude: amplitude)
        var combined: [Float] = []
        combined.reserveCapacity(note1.count + gap.count + note2.count)
        combined.append(contentsOf: note1)
        combined.append(contentsOf: gap)
        combined.append(contentsOf: note2)
        return combined
    }

    /// Pure-Swift WASI-safe sine approximation (7th-order minimax polynomial on `[-pi, pi]`, `< 1e-6` error).
    private static func pureSin(_ radians: Double) -> Double {
        let twoPi = 6.283185307179586
        let pi = 3.141592653589793
        let halfPi = 1.5707963267948966
        var x = radians.truncatingRemainder(dividingBy: twoPi)
        if x > pi { x -= twoPi }
        if x < -pi { x += twoPi }
        if x > halfPi { x = pi - x }
        if x < -halfPi { x = -pi - x }
        let x2 = x * x
        return x * (1.0 - x2 / 6.0 * (1.0 - x2 / 20.0 * (1.0 - x2 / 42.0 * (1.0 - x2 / 72.0))))
    }

    /// Pure-Swift WASI-safe square root via Newton-Raphson iteration.
    private static func pureSqrt(_ v: Double) -> Double {
        guard v > 0 else { return 0 }
        var x = v > 1.0 ? v * 0.5 : 1.0
        for _ in 0..<12 {
            x = 0.5 * (x + v / x)
        }
        return x
    }
}

// MARK: - Pure-Swift RIFF WAVE (`.wav`) PCM Reader & Writer

/// Decoded mono floating-point audio loaded from a RIFF WAVE (`.wav`) container.
public struct ANADecodedWAV: Sendable, Equatable {
    /// Original sample rate in Hertz declared in the `fmt ` chunk.
    public let sampleRateHz: Double
    /// Original channel count (`1` = mono, `2` = stereo, etc.).
    public let originalChannels: Int
    /// Original bits per sample (`8`, `16`, `24`, or `32`).
    public let bitsPerSample: Int
    /// Downmixed normalized mono samples (`-1.0...1.0`) at `sampleRateHz`.
    public let monoSamples: [Float]

    /// Duration in seconds.
    public var durationSeconds: Double {
        guard sampleRateHz > 0 else { return 0 }
        return Double(monoSamples.count) / sampleRateHz
    }
}

/// Errors raised when parsing a RIFF WAVE (`.wav`) audio buffer.
public enum ANAWAVError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidHeader(String)
    case unsupportedFormat(String)

    public var description: String {
        switch self {
        case .invalidHeader(let msg): return "Invalid WAV file: \(msg)"
        case .unsupportedFormat(let msg): return "Unsupported WAV format: \(msg)"
        }
    }
}

/// Pure-Swift, WASI-safe RIFF WAVE PCM reader and writer (Microsoft/IBM Multimedia Spec 1.0, 1991).
///
/// Supports:
/// - Linear PCM (`audioFormat == 1`): 8-bit unsigned, 16-bit signed LE, 24-bit signed LE, 32-bit signed LE
/// - IEEE Float (`audioFormat == 3`): 32-bit float LE
/// - Mono or multi-channel (averaged down to mono for ANA 4.0's mono Sound Manager pipeline)
public enum ANAWAVCodec {

    /// Decode a RIFF WAVE file into normalized mono floating-point samples.
    public static func decode(_ data: Data) throws -> ANADecodedWAV {
        guard data.count >= 44 else {
            throw ANAWAVError.invalidHeader("File shorter than 44-byte RIFF WAVE minimum (\(data.count) B)")
        }
        let s = data.startIndex
        guard data[s] == 0x52, data[s + 1] == 0x49, data[s + 2] == 0x46, data[s + 3] == 0x46, // "RIFF"
              data[s + 8] == 0x57, data[s + 9] == 0x41, data[s + 10] == 0x56, data[s + 11] == 0x45 // "WAVE"
        else {
            throw ANAWAVError.invalidHeader("Missing RIFF/WAVE signature")
        }

        var audioFormat: UInt16 = 0
        var channels: Int = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: Int = 0
        var foundFmt = false
        var dataRange: Range<Int>?

        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = readFourCC(data, at: offset)
            let chunkSize = Int(readLE32(data, at: offset + 4))
            let bodyStart = offset + 8
            let bodyEnd = min(data.count, bodyStart + chunkSize)

            if chunkID == "fmt " {
                guard bodyStart + 16 <= bodyEnd else {
                    throw ANAWAVError.invalidHeader("Truncated 'fmt ' chunk")
                }
                audioFormat = readLE16(data, at: bodyStart)
                channels = Int(readLE16(data, at: bodyStart + 2))
                sampleRate = readLE32(data, at: bodyStart + 4)
                bitsPerSample = Int(readLE16(data, at: bodyStart + 14))
                foundFmt = true
            } else if chunkID == "data" {
                dataRange = bodyStart..<bodyEnd
            }

            // RIFF chunks are word-aligned (padded with 1 byte if chunkSize is odd).
            let padded = chunkSize + (chunkSize & 1)
            offset = bodyStart + padded
            if padded < 0 { break }
        }

        guard foundFmt else {
            throw ANAWAVError.invalidHeader("Missing 'fmt ' chunk")
        }
        guard let range = dataRange else {
            throw ANAWAVError.invalidHeader("Missing 'data' chunk")
        }
        guard channels >= 1 && channels <= 8, sampleRate > 0 else {
            throw ANAWAVError.unsupportedFormat("Invalid channel count \(channels) or sample rate \(sampleRate)")
        }
        guard audioFormat == 1 || audioFormat == 3 else {
            throw ANAWAVError.unsupportedFormat("WAV audioFormat \(audioFormat) is not uncompressed PCM (1) or IEEE Float (3)")
        }

        let bytesPerSample = bitsPerSample / 8
        guard bytesPerSample >= 1 && bytesPerSample <= 4 else {
            throw ANAWAVError.unsupportedFormat("Unsupported WAV bit depth \(bitsPerSample)")
        }
        let frameStride = bytesPerSample * channels
        let frameCount = (range.upperBound - range.lowerBound) / frameStride
        var mono = [Float](repeating: 0, count: frameCount)
        let invChannels = 1.0 / Float(channels)

        for frame in 0..<frameCount {
            let frameBase = range.lowerBound + frame * frameStride
            var acc: Float = 0
            for ch in 0..<channels {
                let pos = frameBase + ch * bytesPerSample
                let val: Float
                if audioFormat == 3 && bitsPerSample == 32 {
                    val = Float(bitPattern: readLE32(data, at: pos))
                } else {
                    switch bitsPerSample {
                    case 8:
                        val = Float(Int(data[s + pos]) - 128) / 128.0
                    case 16:
                        let sample16 = Int16(bitPattern: readLE16(data, at: pos))
                        val = Float(sample16) / 32768.0
                    case 24:
                        let b0 = Int32(data[s + pos])
                        let b1 = Int32(data[s + pos + 1]) << 8
                        let b2 = Int32(Int8(bitPattern: data[s + pos + 2])) << 16
                        val = Float(b0 | b1 | b2) / 8_388_608.0
                    case 32:
                        let sample32 = Int32(bitPattern: readLE32(data, at: pos))
                        val = Float(Double(sample32) / 2_147_483_648.0)
                    default:
                        throw ANAWAVError.unsupportedFormat("Unsupported PCM bit depth \(bitsPerSample)")
                    }
                }
                acc += val
            }
            mono[frame] = max(-1.0, min(1.0, acc * invChannels))
        }

        return ANADecodedWAV(
            sampleRateHz: Double(sampleRate),
            originalChannels: channels,
            bitsPerSample: bitsPerSample,
            monoSamples: mono
        )
    }

    /// Encode normalized mono floating-point samples into a standard 16-bit signed LE RIFF WAVE file.
    public static func encodeMono16BitPCM(
        samples: [Float],
        sampleRateHz: Double = 22050.0
    ) -> Data {
        let sr = UInt32(max(1000, Int(sampleRateHz.rounded())))
        let dataBytes = UInt32(samples.count * 2)
        let riffSize = UInt32(36) &+ dataBytes
        let byteRate = sr &* 2

        var out = Data()
        out.reserveCapacity(44 + samples.count * 2)
        // "RIFF" + size + "WAVE"
        out.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
        appendLE32(&out, riffSize)
        out.append(contentsOf: [0x57, 0x41, 0x56, 0x45])
        // "fmt " chunk (16 bytes, PCM mono 16-bit)
        out.append(contentsOf: [0x66, 0x6D, 0x74, 0x20])
        appendLE32(&out, 16)
        appendLE16(&out, 1) // PCM
        appendLE16(&out, 1) // Mono
        appendLE32(&out, sr)
        appendLE32(&out, byteRate)
        appendLE16(&out, 2) // blockAlign
        appendLE16(&out, 16) // bitsPerSample
        // "data" chunk
        out.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
        appendLE32(&out, dataBytes)
        for sample in samples {
            let s16 = Int16(ANAAudioCodec.floatToSigned16Int(sample))
            appendLE16(&out, UInt16(bitPattern: s16))
        }
        return out
    }

    private static func readFourCC(_ data: Data, at offset: Int) -> String {
        let s = data.startIndex + offset
        let bytes = [data[s], data[s + 1], data[s + 2], data[s + 3]]
        return String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    private static func readLE16(_ data: Data, at offset: Int) -> UInt16 {
        let s = data.startIndex + offset
        return UInt16(data[s]) | (UInt16(data[s + 1]) << 8)
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        let s = data.startIndex + offset
        return UInt32(data[s])
            | (UInt32(data[s + 1]) << 8)
            | (UInt32(data[s + 2]) << 16)
            | (UInt32(data[s + 3]) << 24)
    }

    private static func appendLE16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendLE32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}

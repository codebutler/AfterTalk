// GrayShareServer.swift
// PAPProtocol
//
// Authentic Classic Mac OS Apple GrayShare / Printer Share (Color StyleWriter &
// StyleWriter 1200) ADSP 12-opcode RPC server, wire codec, password cipher, and client.
//
// Reverse-engineered ground-truth binary references:
// - `Printer Share` v1.1.3 (`INIT`/`pbc2`, Mac OS 8.0):
//   - `STR# 128`: confirms ADSP transport (never PAP).
//   - `CODE 13` (`server_Seg`, `FUN_00000582`/`0074`): ADSP Connection Listener
//     (`dspCLInit` `0xFB`, `dspCLListen` `0xF9`, `dspCLDeny` `0xF8`, `dspCLRemove` `0xFA`,
//     `dspOpen` `0xFD` `ocAccept`).
//   - `CODE 12` (`adspRecipient_Seg`, `FUN_000000b2` dispatch table): 12-opcode big-endian
//     RPC protocol (`0x00..0x16` requests -> `0x01..0x17` replies) over EOM-framed ADSP:
//     - `0x00`/`0x01` `FUN_000001ec`: Open / Hello (`version = 0x0100`, `jobToken`, `passwordRequired`)
//     - `0x02`/`0x03` `FUN_00000300`: Close / Abort Session
//     - `0x04`/`0x05` `FUN_0000045a`: Authenticate (`jobToken` + 33B username + 33B XOR-scrambled password)
//     - `0x06`/`0x07` `FUN_00000622`: Query Printer Capability
//     - `0x08`/`0x09` `FUN_000007ae`: Query Installed Fonts
//     - `0x0A`/`0x0B` `FUN_00001398`: Get Status
//     - `0x0C`/`0x0D` `FUN_00001508`: Commit / Cancel Job (`cancelFlag == 0` commits dual-fork spool)
//     - `0x0E`/`0x0F` `FUN_000016e6` (`192a`/`1b74`): Write Spool Data Fork (`0x200`-byte ADSP chunks)
//     - `0x10`/`0x11` `FUN_00000b16`: Get Driver Resource
//     - `0x12`/`0x13` `FUN_00000f9a`: Count / Check Resource
//     - `0x14`/`0x15` `FUN_0000111a`: Send Named Resource / Profile (two chunked handles)
//     - `0x16`/`0x17` `FUN_00000d86`: Add Resource to Spool File (`_AddResource` to resource fork)
// - `StyleWriter 1200` v2.1.1 (`PRER`/`dblo`), `Color SW 1500` v2.2.1 (`PRER`/`chle`),
//   `Color SW 2500` v2.2.1 (`PRER`/`auro`), `Color SW Pro` v1.5.2 (`PRER`/`CRKt`):
//   - `CODE -8224 Chooser` (`0x10f2`, `0x38cc`, `STR -9001`) & `PSEL -8192`: spaceless NBP types
//     `"StyleWriter1200"`, `"ColorStyleWriter2400"`, `"ColorStyleWriterPro"`.
//   - `CODE -8236 RemotePrinter` (`FUN_00000cd4`): Lehmer LCG XOR password cipher (`modulus = 0x7607`,
//     `multiplier = 0x00AB`, seeded with `jobToken`).
//   - `strm 128`: dual-fork QuickDraw spool stream (12 tagged record types: `Indx`, `Shpe`, `Text`,
//     `Rgn `, `Poly`, `BitM`, `PixM`, `Mask`, `CTab`, `PixP`, `Stte`, `Patt`).

public import Foundation
public import AppleTalkCore
import Logging
import Utilities

private let grayShareLogger = Logger(label: "com.codebutler.aftertalk.grayshare")

// MARK: - Protocol Constants, Opcodes & Error Codes

/// Wire constants for Apple GrayShare / `Printer Share` v1.1.3 ADSP RPC.
public enum GrayShareConstants {
    /// Protocol version returned in `0x01` Open/Hello reply (`Printer Share` `CODE 12` `FUN_000001ec`: `0x0100`).
    public static let protocolVersion: UInt16 = 0x0100
    /// Fixed client request header length in bytes (`opcode:1 + pad:1 + txID:4 + payloadLen:4`).
    public static let requestHeaderSize = 10
    /// Fixed server reply header length in bytes (`opcode:1 + pad:1 + txID:4 + payloadLen:4 + errorCode:2`).
    public static let replyHeaderSize = 12
    /// Maximum ADSP read/write chunk size used by `Printer Share` (`0x200` = 512 bytes; `FUN_0000192a`).
    public static let streamChunkSize = 512
    /// Upper safety bound on a single EOM-framed RPC message (64 MiB).
    public static let maxRPCMessageSize = 64 * 1024 * 1024
    /// Default NBP entity types advertised by authentic Classic Mac GrayShare servers
    /// (`STR -9001` / `PSEL -8192` — spaceless!).
    public static let defaultNBPTypes: [String] = [
        "ColorStyleWriter2400",
        "StyleWriter1200",
        "ColorStyleWriterPro",
    ]
    /// Lehmer LCG modulus used by the GrayShare password XOR cipher
    /// (`Printer Share` `CODE 12` `FUN_0000045a` @ `0x0580`; `Color SW 1500` `RemotePrinter` `FUN_00000cd4`).
    public static let passwordCipherModulus: UInt16 = 0x7607 // 30215
    /// Lehmer LCG multiplier used by the GrayShare password XOR cipher
    /// (`Printer Share` `CODE 12` `FUN_0000045a` @ `0x057c`; `Color SW 1500` `RemotePrinter` `FUN_00000cd4`).
    public static let passwordCipherMultiplier: UInt16 = 0x00AB // 171
}

/// Complete 12-opcode client request / server reply table from `Printer Share` v1.1.3
/// `CODE 12` (`adspRecipient_Seg`, `FUN_000000b2` switch dispatch table).
///
/// Client requests are always even (`0x00, 0x02, ..., 0x16`); server replies are always
/// `request + 1` (`0x01, 0x03, ..., 0x17`).
public enum GrayShareOpcode: UInt8, Sendable, Equatable, CaseIterable {
    /// `0x00` (`FUN_000001ec`): Open / Hello session request.
    case openRequest = 0x00
    /// `0x01`: Open / Hello reply (`[version:u16=0x0100][jobToken:u32][passwordRequired:u8][pad:u8]`).
    case openReply = 0x01
    /// `0x02` (`FUN_00000300`): Close / Abort session request (`[jobToken:u32]`).
    case closeRequest = 0x02
    /// `0x03`: Close / Abort session reply (empty payload).
    case closeReply = 0x03
    /// `0x04` (`FUN_0000045a`): Authenticate request (`[jobToken:u32][username:33B][scrambledPassword:33B]`).
    case authenticateRequest = 0x04
    /// `0x05`: Authenticate reply (`errorCode = 0x0702` if password mismatch).
    case authenticateReply = 0x05
    /// `0x06` (`FUN_00000622`): Query printer capability request (`[jobToken:u32][selector:u32]`).
    case queryCapabilityRequest = 0x06
    /// `0x07`: Query printer capability reply (`[value:u32]`).
    case queryCapabilityReply = 0x07
    /// `0x08` (`FUN_000007ae`): Query installed fonts request (`[jobToken:u32][fontCount:i16]...`).
    case queryFontsRequest = 0x08
    /// `0x09`: Query installed fonts reply (`[(fontID:i16, index:u16)]` per font).
    case queryFontsReply = 0x09
    /// `0x0A` (`FUN_00001398`): Get printer status request (`[jobToken:u32]`).
    case getStatusRequest = 0x0A
    /// `0x0B`: Get printer status reply (`[status:u32]`).
    case getStatusReply = 0x0B
    /// `0x0C` (`FUN_00001508`): Commit or cancel spool job request (`[jobToken:u32][cancelFlag:u16]`).
    case commitJobRequest = 0x0C
    /// `0x0D`: Commit or cancel spool job reply (empty payload).
    case commitJobReply = 0x0D
    /// `0x0E` (`FUN_000016e6`/`192a`/`1b74`): Write spool data fork request (`[jobToken:u32][flag:u8][pad:u8][byteCount:u32][data...]`).
    case writeDataForkRequest = 0x0E
    /// `0x0F`: Write spool data fork reply (empty payload).
    case writeDataForkReply = 0x0F
    /// `0x10` (`FUN_00000b16`): Get host driver resource request (`[jobToken:u32][resType:4B][resID:i16]`).
    case getDriverResourceRequest = 0x10
    /// `0x11`: Get host driver resource reply (`[byteCount:u32][rawResourceBytes...]`).
    case getDriverResourceReply = 0x11
    /// `0x12` (`FUN_00000f9a`): Count / check host driver resources request (`[jobToken:u32][resType:4B]`).
    case countResourceRequest = 0x12
    /// `0x13`: Count / check host driver resources reply (`[count:u32]`).
    case countResourceReply = 0x13
    /// `0x14` (`FUN_0000111a`): Send named resource / ColorSync profile request (`[jobToken:u32][len1:u32][len2:u32][buf1][buf2]`).
    case sendNamedResourceRequest = 0x14
    /// `0x15`: Send named resource / ColorSync profile reply (empty payload).
    case sendNamedResourceReply = 0x15
    /// `0x16` (`FUN_00000d86`): Add resource to spool file resource fork (`[jobToken:u32][resType:4B][resID:i16][useIDFlag:u16][byteCount:u32][bytes...]`).
    case addSpoolResourceRequest = 0x16
    /// `0x17`: Add resource to spool file reply (empty payload).
    case addSpoolResourceReply = 0x17

    /// Corresponding server reply opcode (`rawValue + 1`) for an even client request opcode.
    public var replyOpcode: GrayShareOpcode? {
        guard (rawValue & 0x01) == 0 else { return nil }
        return GrayShareOpcode(rawValue: rawValue + 1)
    }
}

/// Mac OS `OSErr` / `Printer Share` error codes returned in the 12-byte server reply header
/// (`CODE 12` `adspRecipient_Seg`).
public enum GrayShareErrorCode {
    /// `0`: Operation succeeded (`noErr`).
    public static let noError: Int16 = 0
    /// `0x0702` (1794): Password mismatch or unauthenticated session (`FUN_0000045a`, `0x0622`, `0x07ae`, `0x0d86`).
    public static let badPassword: Int16 = 0x0702
    /// `0x0710` (1808): Failed to create new spool job (`FUN_000001ec`).
    public static let cannotCreateJob: Int16 = 0x0710
    /// `0x0711` (1809): Unknown or null `jobToken` (`FUN_00000300`, `0x045a`, `0x0622`, `0x07ae`, `0x0b16`, `0x0f9a`, `0x111a`, `0x1398`).
    public static let invalidJobToken: Int16 = 0x0711
    /// `0x0714` (1812): Invalid spool file token during data/resource write or commit (`FUN_00000d86`, `0x1508`, `0x16e6`).
    public static let invalidSpoolJob: Int16 = 0x0714
    /// `0x0756` (1878): Premature ADSP EOM while reading chunked payload (`FUN_000007ae`, `0x0d86`, `0x111a`, `0x192a`).
    public static let prematureEOM: Int16 = 0x0756
    /// `-192` (`resNotFound`): Requested Mac resource does not exist on host printer (`FUN_00000b16`).
    public static let resourceNotFound: Int16 = -192
}

// MARK: - Password XOR Stream Cipher (Verified from 68k Disassembly)

/// Deterministic Lehmer LCG XOR stream cipher used by GrayShare opcode `0x04` (Authenticate).
///
/// Verified instruction-for-instruction against:
/// - `Color SW 1500` `CODE -8236 RemotePrinter` `FUN_00000cd4` (`0x0cd4..0x0de2`)
/// - `Printer Share` v1.1.3 `CODE 12` `FUN_0000045a` (`0x057c..0x05a2`):
///   `modulus = 0x7607` (30215), `multiplier = 0x00AB` (171), `seed = jobToken`.
///
/// Because the cipher is a symmetric XOR stream, ``transform(_:seed:modulus:multiplier:)``
/// performs both client-side scrambling and server-side descrambling.
public enum GraySharePasswordCipher {
    /// Scramble or descramble a byte buffer (typically a 33-byte `Str32` Pascal password block)
    /// using the authentic Classic Mac GrayShare Lehmer LCG XOR stream.
    public static func transform(
        _ input: Data,
        seed: UInt32,
        modulus: UInt16 = GrayShareConstants.passwordCipherModulus,
        multiplier: UInt16 = GrayShareConstants.passwordCipherMultiplier
    ) -> Data {
        guard !input.isEmpty else { return Data() }
        let mod32 = UInt32(modulus)
        let mul32 = UInt32(multiplier)

        // Initial seed folding (`0x0cfa..0x0d38` in `FUN_00000cd4`):
        // D3 = ((seed >> 16) + seed) & 0xFFFF; if Int16(D3) > Int16(modulus) { D3 = (D3 - modulus) & 0xFFFF }
        var folded = ((seed >> 16) &+ seed) & 0xFFFF
        if Int16(bitPattern: UInt16(folded)) > Int16(bitPattern: modulus) {
            folded = (folded &- mod32) & 0xFFFF
        }
        var stateLow = UInt16(folded)

        var output = Data(capacity: input.count)
        for byte in input {
            // Per-byte LCG step (`0x0d4e..0x0dd4` in `FUN_00000cd4`):
            // t = UInt32(stateLow) * multiplier
            // q = t / modulus; r = t - q * modulus
            // if Int16(lowWord(r)) <= 0 { lowWord += modulus }
            // xorByte = UInt8(lowWord & 0xFF)
            let product = UInt32(stateLow) &* mul32
            let quotient = product / mod32
            let remainder = product &- (quotient &* mod32)
            var nextWord = Int16(bitPattern: UInt16(remainder & 0xFFFF))
            if nextWord <= 0 {
                nextWord = nextWord &+ Int16(bitPattern: modulus)
            }
            let uNext = UInt16(bitPattern: nextWord)
            let keyByte = UInt8(uNext & 0xFF)
            output.append(byte ^ keyByte)
            stateLow = uNext
        }
        return output
    }
}

// MARK: - Wire Headers & Codec

/// 10-byte big-endian GrayShare client request header (`Printer Share` v1.1.3 `CODE 12` `FUN_00002050`).
public struct GrayShareRequestHeader: Equatable, Sendable {
    /// Even request opcode (`0x00, 0x02, ..., 0x16`).
    public let opcode: UInt8
    /// Reserved padding byte (always `0x00`).
    public let pad: UInt8
    /// 32-bit big-endian transaction/correlation ID echoed in the server reply.
    public let txID: UInt32
    /// 32-bit big-endian payload length following this 10-byte header.
    public let payloadLength: UInt32

    public init(opcode: UInt8, pad: UInt8 = 0, txID: UInt32, payloadLength: UInt32) {
        self.opcode = opcode
        self.pad = pad
        self.txID = txID
        self.payloadLength = payloadLength
    }

    public init(opcode: GrayShareOpcode, txID: UInt32, payloadLength: UInt32) {
        self.init(opcode: opcode.rawValue, pad: 0, txID: txID, payloadLength: payloadLength)
    }

    /// Encode this 10-byte request header in big-endian byte order.
    public func encode() -> Data {
        var out = Data(capacity: GrayShareConstants.requestHeaderSize)
        out.append(opcode)
        out.append(pad)
        appendBE32(txID, to: &out)
        appendBE32(payloadLength, to: &out)
        return out
    }

    /// Decode a 10-byte big-endian request header from the leading bytes of `data`.
    public static func decode(_ data: Data) -> GrayShareRequestHeader? {
        guard data.count >= GrayShareConstants.requestHeaderSize else { return nil }
        let s = data.startIndex
        return GrayShareRequestHeader(
            opcode: data[s],
            pad: data[s + 1],
            txID: readBE32(data, at: s + 2),
            payloadLength: readBE32(data, at: s + 6)
        )
    }
}

/// 12-byte big-endian GrayShare server reply header (`Printer Share` v1.1.3 `CODE 12` `0x8fa`).
public struct GrayShareReplyHeader: Equatable, Sendable {
    /// Odd reply opcode (`requestOpcode + 1`, i.e., `0x01, 0x03, ..., 0x17`).
    public let opcode: UInt8
    /// Reserved padding byte (always `0x00`).
    public let pad: UInt8
    /// 32-bit big-endian transaction/correlation ID echoed from the client request.
    public let txID: UInt32
    /// 32-bit big-endian payload length following this 12-byte header.
    public let payloadLength: UInt32
    /// 16-bit big-endian signed Mac OS `OSErr` (`0 = noErr`, `0x0702 = badPassword`, etc.).
    public let errorCode: Int16

    public init(opcode: UInt8, pad: UInt8 = 0, txID: UInt32, payloadLength: UInt32, errorCode: Int16 = 0) {
        self.opcode = opcode
        self.pad = pad
        self.txID = txID
        self.payloadLength = payloadLength
        self.errorCode = errorCode
    }

    public init(opcode: GrayShareOpcode, txID: UInt32, payloadLength: UInt32, errorCode: Int16 = 0) {
        self.init(opcode: opcode.rawValue, pad: 0, txID: txID, payloadLength: payloadLength, errorCode: errorCode)
    }

    /// Encode this 12-byte reply header in big-endian byte order.
    public func encode() -> Data {
        var out = Data(capacity: GrayShareConstants.replyHeaderSize)
        out.append(opcode)
        out.append(pad)
        appendBE32(txID, to: &out)
        appendBE32(payloadLength, to: &out)
        appendBE16(UInt16(bitPattern: errorCode), to: &out)
        return out
    }

    /// Decode a 12-byte big-endian reply header from the leading bytes of `data`.
    public static func decode(_ data: Data) -> GrayShareReplyHeader? {
        guard data.count >= GrayShareConstants.replyHeaderSize else { return nil }
        let s = data.startIndex
        return GrayShareReplyHeader(
            opcode: data[s],
            pad: data[s + 1],
            txID: readBE32(data, at: s + 2),
            payloadLength: readBE32(data, at: s + 6),
            errorCode: Int16(bitPattern: readBE16(data, at: s + 10))
        )
    }
}

// MARK: - Spool Job & Configuration Types

/// A Mac OS resource added to a GrayShare spool file's resource fork via opcode `0x16`
/// (`Printer Share` v1.1.3 `CODE 12` `FUN_00000d86`, `_AddResource`).
public struct GrayShareSpoolResource: Equatable, Sendable {
    /// Four-character Mac OS resource type (e.g., `"PREC"`, `"prof"`, `"strm"`, `"FOND"`).
    public let type: String
    /// Raw 32-bit big-endian Mac OS `ResType`.
    public let rawType: UInt32
    /// Signed 16-bit Mac OS resource ID (explicit or server-assigned when `useIDFlag == 0`).
    public let id: Int16
    /// Raw resource bytes.
    public let data: Data

    public init(type: String, id: Int16, data: Data) {
        self.type = type
        self.rawType = fourCharToUInt32(type)
        self.id = id
        self.data = data
    }

    public init(rawType: UInt32, id: Int16, data: Data) {
        self.rawType = rawType
        self.type = uint32ToFourChar(rawType)
        self.id = id
        self.data = data
    }
}

/// Named resource / profile pair uploaded via opcode `0x14` (`FUN_0000111a`, e.g., ColorSync profiles).
public struct GrayShareNamedResource: Equatable, Sendable {
    /// First handle payload uploaded in opcode `0x14`.
    public let primaryData: Data
    /// Second handle payload uploaded in opcode `0x14`.
    public let secondaryData: Data

    public init(primaryData: Data, secondaryData: Data) {
        self.primaryData = primaryData
        self.secondaryData = secondaryData
    }
}

/// Complete dual-fork Classic Mac QuickDraw `strm` print spool job committed over GrayShare ADSP
/// (`Printer Share` v1.1.3 `CODE 12` opcode `0x0C` with `cancelFlag == 0`).
public struct GrayShareSpoolJob: Equatable, Sendable {
    /// Unique job identifier.
    public let id: UUID
    /// 32-bit session `jobToken` allocated in opcode `0x01`.
    public let jobToken: UInt32
    /// Accumulated QuickDraw `strm` spool **data fork** bytes (from opcode `0x0E`).
    public let dataFork: Data
    /// Accumulated spool **resource fork** records (`PREC`, ColorSync profiles, etc., from opcode `0x16`).
    public let resources: [GrayShareSpoolResource]
    /// Named resources / profiles uploaded via opcode `0x14`.
    public let namedResources: [GrayShareNamedResource]
    /// Client username provided during opcode `0x04` Authenticate, if any.
    public let username: String?
    /// Originating Classic Mac AppleTalk address.
    public let sourceAddress: AppleTalkAddress
    /// Timestamp when the job was committed.
    public let receivedAt: Date
    /// Virtual printer name that accepted the job.
    public let printerName: String

    public init(
        id: UUID = UUID(),
        jobToken: UInt32,
        dataFork: Data,
        resources: [GrayShareSpoolResource] = [],
        namedResources: [GrayShareNamedResource] = [],
        username: String? = nil,
        sourceAddress: AppleTalkAddress,
        receivedAt: Date = Date(),
        printerName: String = ""
    ) {
        self.id = id
        self.jobToken = jobToken
        self.dataFork = dataFork
        self.resources = resources
        self.namedResources = namedResources
        self.username = username
        self.sourceAddress = sourceAddress
        self.receivedAt = receivedAt
        self.printerName = printerName
    }

    /// Convert this GrayShare spool job into a unified ``PAPReceivedJob`` tagged with
    /// ``ClassicPrinterType/styleWriter`` for integration with ``PAPMultiPrinterServer``
    /// and ``PrintOutputBackend``.
    public func asReceivedPrintJob() -> PAPReceivedJob {
        let title = username.map { "GrayShare Job (\($0))" } ?? "Color StyleWriter Job"
        return PAPReceivedJob(
            id: id,
            data: dataFork,
            metadata: PostScriptMetadata(title: title, creator: "Printer Share (GrayShare)", forUser: username),
            sourceAddress: sourceAddress,
            receivedAt: receivedAt,
            printerType: .styleWriter,
            printerName: printerName
        )
    }
}

/// Configuration for ``GrayShareServer``.
public struct GrayShareServerConfiguration: Sendable, Equatable {
    /// NBP object name advertised on the AppleTalk network (<= 32 MacRoman bytes).
    public var printerName: String
    /// Canonical spaceless NBP entity type (default `"ColorStyleWriter2400"` per `STR -9001`).
    public var nbpType: String
    /// Additional spaceless NBP entity types advertised simultaneously
    /// (default `["StyleWriter1200", "ColorStyleWriterPro"]`).
    public var additionalNBPTypes: [String]
    /// AppleTalk zone (`"*"` for local default zone).
    public var zone: String
    /// Listening DDP socket for standalone / multiplexed ADSP Listener (default `247` / `0xF7`).
    public var listenerSocket: UInt8
    /// Optional password protecting the shared StyleWriter (if `nil` or empty, `passwordRequired = 0`).
    public var password: String?
    /// Optional printer capability values returned for opcode `0x06` selectors.
    public var capabilities: [UInt32: UInt32]
    /// Status word returned for opcode `0x0A` Get Status (`0` = idle/ready).
    public var statusWord: UInt32
    /// Optional host driver resources served by opcodes `0x10` (Get) and `0x12` (Count).
    public var driverResources: [GrayShareSpoolResource]
    /// Optional installed host font table (lowercase Mac font name -> Mac font ID) for opcode `0x08`.
    public var installedFonts: [String: Int16]
    /// Enabled Mac OS `ScriptCode` values answered for opcode `0x08` (`Printer Share` `CODE 12`
    /// `FUN_000007ae @ 0x9c0`: `GetScriptVariable(scriptCode, smScriptEnabled)`). Defaults to
    /// `[0]` (`smRoman`); returning `0xFFF9` for `smRoman` causes Classic drivers to abort with
    /// *"The international script system used in this document is not available"*.
    public var installedScripts: Set<UInt16>
    /// Underlying ADSP configuration applied to the ``ADSPListener``.
    public var adspConfiguration: ADSPConfiguration
    /// Maximum bytes one session may spool (data fork plus resources) before it is disconnected.
    public var maxSpoolBytes: Int
    /// Maximum simultaneous client sessions; further connections are closed at once.
    public var maxSessions: Int

    /// Default host driver resources advertised for opcode `0x10` (`Get Driver Resource`).
    ///
    /// Classic Mac OS `Color SW 2400` / `2500` / `1500` / `StyleWriter 1200` Chooser drivers
    /// immediately issue `0x10 ('vers', 1)` after `0x00` Open/Hello to check host driver version
    /// compatibility (*Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 7 p. 7-69; verified
    /// live against System 7.5.5 `Color SW 2400`). Returning `resNotFound (-192)` aborts Chooser
    /// setup, so we synthesize a valid standard Mac OS `'vers'` ID 1 resource (`2.2.1` final US).
    public static let defaultDriverResources: [GrayShareSpoolResource] = {
        var vers1 = Data([
            0x02,       // majorRev BCD (2)
            0x21,       // minorAndBugRev BCD (2.1 -> 2.2.1)
            0x80,       // stage (final = 0x80)
            0x00,       // nonRelRev (0)
            0x00, 0x00, // regionCode (verUS = 0)
        ])
        let shortVer = "2.2.1"
        vers1.append(UInt8(shortVer.utf8.count))
        vers1.append(contentsOf: shortVer.utf8)
        let longVer = "2.2.1, AfterTalk GrayShare"
        vers1.append(UInt8(longVer.utf8.count))
        vers1.append(contentsOf: longVer.utf8)

        // Authentic Color StyleWriter 2400/2500 `'ENGC' ID 1` engine capabilities descriptor
        // (54 bytes, verified against Mac OS 8.0/8.1 `Color SW 2500` v2.2.1): requested via
        // GrayShare opcode `0x10` during print spooling; advertises 180x180 and 360x360 dpi
        // color BubbleJet output modes (`0x00B4` = 180 dpi, `0x0168` = 360 dpi).
        let engc1 = Data([
            0x00, 0x01, 0x00, 0x01, 0x00, 0x64, 0x00, 0x01,
            0x00, 0x01, 0x01, 0x90, 0x3A, 0x00, 0x00, 0x01,
            0x00, 0x18, 0x00, 0x18, 0x00, 0x0F, 0x00, 0x21,
            0x03, 0xCD, 0x00, 0x00, 0x00, 0x05, 0x0D, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x03, 0x00, 0xB4, 0x00, 0xB4, 0x01, 0x68,
            0x01, 0x68, 0x01, 0x68, 0x01, 0x68,
        ])
        return [
            GrayShareSpoolResource(rawType: 0x7665_7273, id: 1, data: vers1), // 'vers' ID 1
            GrayShareSpoolResource(rawType: 0x7665_7273, id: 2, data: vers1), // 'vers' ID 2
            GrayShareSpoolResource(rawType: 0x454E_4743, id: 1, data: engc1), // 'ENGC' ID 1
        ]
    }()

    /// Default Classic Mac OS `Gestalt` capability values answered for GrayShare opcode `0x06`
    /// (`Printer Share` v1.1.3 `CODE 12` `FUN_00000622` -> `_Gestalt`).
    ///
    /// Classic Color StyleWriter drivers (`Color SW 2400/2500`) query `'qd  '` (`gestaltQuickdrawVersion`)
    /// before spooling color documents and abort with *"does not have Color QuickDraw"* if it returns `0`
    /// (`gestaltOriginalQD`). Advertising `gestalt32BitQD13` (`0x0230`) enables full Color QuickDraw spooling.
    public static let defaultCapabilities: [UInt32: UInt32] = [
        0x7164_2020: 0x0000_0230, // 'qd  ' (gestaltQuickdrawVersion = gestalt32BitQD13)
        0x7164_7277: 0x0000_000F, // 'qdrw' (gestaltQuickdrawFeatures: color + deep GWorlds + direct PixMaps)
        0x7379_7376: 0x0000_0810, // 'sysv' (gestaltSystemVersion = Mac OS 8.1)
    ]

    public init(
        printerName: String = ClassicPrinterType.styleWriter.defaultPrinterName,
        nbpType: String = ClassicPrinterType.styleWriter.nbpType,
        additionalNBPTypes: [String] = ClassicPrinterType.styleWriter.aliasNBPTypes,
        zone: String = "*",
        listenerSocket: UInt8 = ClassicPrinterType.styleWriter.defaultSLSSocket,
        password: String? = nil,
        capabilities: [UInt32: UInt32] = GrayShareServerConfiguration.defaultCapabilities,
        statusWord: UInt32 = 0,
        driverResources: [GrayShareSpoolResource] = GrayShareServerConfiguration.defaultDriverResources,
        installedFonts: [String: Int16] = [:],
        installedScripts: Set<UInt16> = [0],
        adspConfiguration: ADSPConfiguration = .standard,
        maxSpoolBytes: Int = PAPServerConfiguration.defaultMaxJobBytes,
        maxSessions: Int = 8
    ) {
        self.maxSpoolBytes = max(1, maxSpoolBytes)
        self.maxSessions = max(1, maxSessions)
        self.printerName = printerName
        self.nbpType = nbpType
        self.additionalNBPTypes = additionalNBPTypes
        self.zone = zone
        self.listenerSocket = listenerSocket
        self.password = password
        self.capabilities = capabilities
        self.statusWord = statusWord
        self.driverResources = driverResources
        self.installedFonts = installedFonts
        self.installedScripts = installedScripts
        self.adspConfiguration = adspConfiguration
    }

    /// Derive a ``GrayShareServerConfiguration`` from a ``PAPServerConfiguration``
    /// (used by ``PAPMultiPrinterServer`` when hosting `.styleWriter`).
    public init(from papConfig: PAPServerConfiguration, adspConfiguration: ADSPConfiguration = .standard) {
        self.init(
            printerName: papConfig.printerName,
            nbpType: papConfig.nbpType,
            additionalNBPTypes: papConfig.additionalNBPTypes,
            zone: papConfig.zone,
            listenerSocket: papConfig.slsSocket,
            adspConfiguration: adspConfiguration,
            maxSpoolBytes: papConfig.maxJobBytes
        )
    }

    /// All NBP entity types advertised by this GrayShare server (canonical + deduplicated aliases).
    public var allAdvertisedNBPTypes: [String] {
        var result = [nbpType]
        for alias in additionalNBPTypes where !result.contains(where: { $0.caseInsensitiveCompare(alias) == .orderedSame }) {
            result.append(alias)
        }
        return result
    }
}

// MARK: - Deterministic 12-Opcode GrayShare RPC Session State Machine

/// Pure, deterministic GrayShare 12-opcode RPC session state machine implementing
/// `Printer Share` v1.1.3 `CODE 12` (`adspRecipient_Seg`, `FUN_000000b2` dispatch table).
///
/// Decoupled from ADSP transport I/O so every opcode (`0x00..0x17`), password auth transform,
/// font table lookup, driver resource query, and dual-fork spool assembly can be verified
/// deterministically in unit tests as well as driven live by ``GrayShareServer``.
public struct GrayShareSessionHandler: Sendable {
    /// Result of dispatching a single client RPC message.
    public struct DispatchResult: Equatable, Sendable {
        /// Encoded 12-byte reply header + reply payload to transmit over ADSP with `eom = true`.
        public let replyFrame: Data
        /// Populated when opcode `0x0C` commits a job (`cancelFlag == 0`).
        public let committedJob: GrayShareSpoolJob?
        /// True when opcode `0x02` cleanly closed the session.
        public let shouldClose: Bool

        public init(replyFrame: Data, committedJob: GrayShareSpoolJob? = nil, shouldClose: Bool = false) {
            self.replyFrame = replyFrame
            self.committedJob = committedJob
            self.shouldClose = shouldClose
        }
    }

    public let configuration: GrayShareServerConfiguration
    public let sourceAddress: AppleTalkAddress

    private var activeJobToken: UInt32?
    /// Non-zero spool-job handle issued by opcode `0x0A` (`Printer Share` `CODE 12` `FUN_00001398 @ 0x14b6`).
    private var activeSpoolToken: UInt32?
    private var isAuthenticated: Bool = false
    private var username: String?
    private var dataFork = Data()
    private var spoolResources: [GrayShareSpoolResource] = []
    private var namedResources: [GrayShareNamedResource] = []
    private var nextAutoResourceID: Int16 = 128
    /// Bytes held by `dataFork`, `spoolResources` and `namedResources`.
    private var spooledBytes = 0
    private var tokenGenerator: UInt32

    /// Create a new GrayShare session state machine for one accepted ADSP connection.
    public init(
        configuration: GrayShareServerConfiguration = GrayShareServerConfiguration(),
        sourceAddress: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: 0),
        initialJobToken: UInt32 = 0x4753_0001
    ) {
        self.configuration = configuration
        self.sourceAddress = sourceAddress
        self.tokenGenerator = initialJobToken == 0 ? 1 : initialJobToken
    }

    /// Process one complete EOM-framed client RPC message (`10B header + payload`) and
    /// return the encoded reply frame (`12B header + replyPayload`) and any committed job.
    public mutating func handleMessage(_ message: Data) -> DispatchResult? {
        guard let reqHeader = GrayShareRequestHeader.decode(message) else {
            return nil
        }
        let payloadStart = message.index(message.startIndex, offsetBy: GrayShareConstants.requestHeaderSize)
        let payload = Data(message[payloadStart..<message.endIndex])

        guard let opcode = GrayShareOpcode(rawValue: reqHeader.opcode),
              let replyOpcode = opcode.replyOpcode else {
            // Unknown opcode: echo opcode+1 with no payload and invalidJobToken error.
            let hdr = GrayShareReplyHeader(
                opcode: reqHeader.opcode &+ 1,
                txID: reqHeader.txID,
                payloadLength: 0,
                errorCode: GrayShareErrorCode.invalidJobToken
            )
            return DispatchResult(replyFrame: hdr.encode())
        }

        // Writes accumulate until commit, so bound them per session. Ending the session (`nil`)
        // discards the spool, as if the client had disconnected.
        switch opcode {
        case .writeDataForkRequest, .sendNamedResourceRequest, .addSpoolResourceRequest:
            // The 10-byte request header is counted too, so empty resources are not free.
            spooledBytes += message.count
            guard spooledBytes <= configuration.maxSpoolBytes else { return nil }
        default:
            break
        }

        switch opcode {
        case .openRequest:
            return handleOpen(txID: reqHeader.txID, replyOpcode: replyOpcode)
        case .closeRequest:
            return handleClose(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .authenticateRequest:
            return handleAuthenticate(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .queryCapabilityRequest:
            return handleQueryCapability(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .queryFontsRequest:
            return handleQueryFonts(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .getStatusRequest:
            return handleGetStatus(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .commitJobRequest:
            return handleCommitJob(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .writeDataForkRequest:
            return handleWriteDataFork(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .getDriverResourceRequest:
            return handleGetDriverResource(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .countResourceRequest:
            return handleCountResource(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .sendNamedResourceRequest:
            return handleSendNamedResource(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        case .addSpoolResourceRequest:
            return handleAddSpoolResource(txID: reqHeader.txID, payload: payload, replyOpcode: replyOpcode)
        default:
            return nil
        }
    }

    // MARK: - Individual Opcode Handlers (CODE 12 FUN_000001ec..000016e6)

    /// `0x00` -> `0x01` Open / Hello (`FUN_000001ec`).
    /// Reply payload (8 bytes): `[version: u16 = 0x0100][jobToken: u32][passwordRequired: u8][pad: u8]`.
    private mutating func handleOpen(txID: UInt32, replyOpcode: GrayShareOpcode) -> DispatchResult {
        let token = allocateJobToken()
        activeJobToken = token
        spooledBytes = 0
        dataFork.removeAll(keepingCapacity: true)
        spoolResources.removeAll(keepingCapacity: true)
        namedResources.removeAll(keepingCapacity: true)
        username = nil
        nextAutoResourceID = 128

        let requiresPassword = !(configuration.password?.isEmpty ?? true)
        // Per `FUN_000001ec`: when passwordRequired == 0, session is pre-authenticated (`*(param_1 + 0x42) = 1`).
        isAuthenticated = !requiresPassword

        var body = Data(capacity: 8)
        appendBE16(GrayShareConstants.protocolVersion, to: &body)
        appendBE32(token, to: &body)
        body.append(requiresPassword ? 1 : 0)
        body.append(0)
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError, payload: body)
    }

    /// `0x02` -> `0x03` Close / Abort Session (`FUN_00000300`).
    private mutating func handleClose(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 4 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }
        let token = readBE32(payload, at: payload.startIndex)
        guard isValidToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }
        resetJobState()
        return DispatchResult(
            replyFrame: GrayShareReplyHeader(opcode: replyOpcode, txID: txID, payloadLength: 0, errorCode: 0).encode(),
            committedJob: nil,
            shouldClose: true
        )
    }

    /// `0x04` -> `0x05` Authenticate (`FUN_0000045a`).
    /// Request payload (70 bytes): `[jobToken: u32][username Str32: 33B][scrambledPassword Str32: 33B]`.
    private mutating func handleAuthenticate(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 70 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }

        // Bytes 4..<37: client username as Mac Pascal Str32 (`CopyPString` at `0x056c`).
        let userBlock = Data(payload[(s + 4)..<(s + 37)])
        if let parsedUser = decodePascalStr32(userBlock), !parsedUser.isEmpty {
            username = parsedUser
        }

        // Bytes 37..<70: 33-byte Lehmer LCG XOR-scrambled password Str32 (`0x0570..0x05a2`).
        let scrambled = Data(payload[(s + 37)..<(s + 70)])
        if let expectedPassword = configuration.password, !expectedPassword.isEmpty {
            let descrambled = GraySharePasswordCipher.transform(scrambled, seed: token)
            let candidate = decodePascalStr32(descrambled) ?? ""
            // Classic Mac `EqualString(..., caseSens: false, diacSens: false)` (`0x05be`).
            if candidate.caseInsensitiveCompare(expectedPassword) == .orderedSame {
                isAuthenticated = true
                return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError)
            } else {
                isAuthenticated = false
                return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword)
            }
        } else {
            isAuthenticated = true
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError)
        }
    }

    /// `0x06` -> `0x07` Query Printer Capability (`FUN_00000622`).
    /// Request (8B): `[jobToken: u32][selector: u32]`. Reply (4B): `[value: u32]`.
    private func handleQueryCapability(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 8 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword, payload: zero4())
        }
        let selector = readBE32(payload, at: s + 4)
        let value = configuration.capabilities[selector] ?? 0
        var body = Data(capacity: 4)
        appendBE32(value, to: &body)
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError, payload: body)
    }

    /// `0x08` -> `0x09` Query Installed Fonts (`FUN_000007ae`).
    ///
    /// Request layout (`0x8b2(..., 10, 0)` + per-font `0x8aa`):
    /// - Fixed 10-byte sub-header: `[jobToken: u32][fontCount: i16][reserved: 4B]` (also accepts
    ///   compact 6-byte `[jobToken: u32][fontCount: i16]` if no reserved tail).
    /// - Followed by `fontCount` entries of `[hint: u16][pascalLen: u8][nameBytes...]` (padded to
    ///   2-byte alignment as needed; each entry starts with 4 bytes `[hint: u16][len: u8][firstChar]`).
    ///
    /// Reply payload: `4 * fontCount` bytes, each `(fontID: i16 BE, index: u16 BE)`.
    /// Returning `fontID = -1` (`0xFFFF`) with `index = 0xFFF9` tells the Classic Mac driver the
    /// font is not host-resident so it embeds glyph outlines/bitmaps in the QuickDraw `strm` spool.
    private func handleQueryFonts(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 6 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword)
        }

        let fontCount = max(0, Int(Int16(bitPattern: readBE16(payload, at: s + 4))))
        // Authentic `FUN_000007ae` reads a 10-byte sub-header (`local_4a` 4B + `local_46` 2B + 4B pad).
        var cursor = min(payload.endIndex, s + (payload.count >= 10 ? 10 : 6))
        var replyBody = Data(capacity: fontCount * 4)

        for _ in 0..<fontCount {
            var replyScript: UInt16 = 0xFFF9
            var resolvedFontID: Int16 = -1

            if cursor + 3 <= payload.endIndex {
                let entryScript = readBE16(payload, at: cursor)
                let nameLen = Int(payload[cursor + 2])
                let nameStart = cursor + 3
                let nameEnd = min(payload.endIndex, nameStart + nameLen)
                let fontName = AppleTalkNameCodec.decode(payload[nameStart..<nameEnd]).lowercased()
                // Advance cursor past 2B scriptCode + 1B len + nameLen (padded to even byte boundary,
                // verified against live Mac OS 8.1 Color SW 2500 wire capture & `FUN_000007ae @ 0x9b8`).
                let consumed = 3 + nameLen
                cursor = min(payload.endIndex, cursor + consumed + (consumed & 1))

                // `Printer Share` `CODE 12` `FUN_000007ae @ 0x9c0..0xa20`:
                // Check `GetScriptVariable(entryScript, smScriptEnabled)`. If the script is NOT
                // installed on the host, return `(fontID = -1, script = 0xFFF9)`. If the script IS
                // installed (e.g. `smRoman = 0`), echo `entryScript` and return `fontID` (or `-1`
                // if the font itself is not host-resident so the client embeds it in the spool).
                if configuration.installedScripts.contains(entryScript) {
                    replyScript = entryScript
                    if let knownID = configuration.installedFonts[fontName] {
                        resolvedFontID = knownID
                    }
                }
            }

            appendBE16(UInt16(bitPattern: resolvedFontID), to: &replyBody)
            appendBE16(replyScript, to: &replyBody)
        }

        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError, payload: replyBody)
    }

    /// `0x0A` -> `0x0B` Begin / Create Spool Job (`Printer Share` `CODE 12` `FUN_00001398 @ 0x14b6`).
    ///
    /// Request (4B): `[sessionToken: u32]`.
    /// Reply (4B): `[spoolJobToken: u32]` (non-zero handle passed by the client into subsequent
    /// `0x0E` Write Data Fork, `0x16` Add Spool Resource, `0x14` Send Named Resource, and `0x0C`
    /// Commit/Cancel Job requests; verified in `FUN_00001398 @ 0x14b6`, `FUN_00001508`, `FUN_000016e6`
    /// and live against Mac OS 8.1 `Color SW 2500`).
    private mutating func handleGetStatus(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 4 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        let token = readBE32(payload, at: payload.startIndex)
        guard isValidToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword, payload: zero4())
        }
        let spoolToken: UInt32
        if configuration.statusWord != 0 {
            spoolToken = configuration.statusWord
        } else {
            let candidate = token ^ 0x0080_0000
            spoolToken = candidate == 0 ? 1 : candidate
        }
        activeSpoolToken = spoolToken
        var body = Data(capacity: 4)
        appendBE32(spoolToken, to: &body)
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError, payload: body)
    }

    /// `0x0C` -> `0x0D` Commit / Cancel Job (`Printer Share` `CODE 12` `FUN_00001508`).
    ///
    /// Request (6B): `[spoolJobToken: u32][cancelFlag: u8][pad: u8]`.
    /// Verified in `FUN_00001508 @ 0x160e`: `cancelFlag` is a single `char` byte at offset `+4`
    /// (`local_4a == 0` commits; non-zero cancels), while byte `+5` is an uninitialized 68k struct
    /// alignment pad byte (observed live as `0x98` on Mac OS 8.1 `Color SW 2500`).
    private mutating func handleCommitJob(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 5 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidSpoolJob)
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidSpoolToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidSpoolJob)
        }
        // The open-session token doubles as a spool token here, so check authentication like
        // every other opcode (`FUN_00000622` returns `0x0702` for an unauthenticated session).
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword)
        }
        let cancelFlag = payload[s + 4]

        var committed: GrayShareSpoolJob?
        if cancelFlag == 0 {
            committed = GrayShareSpoolJob(
                jobToken: token,
                dataFork: dataFork,
                resources: spoolResources,
                namedResources: namedResources,
                username: username,
                sourceAddress: sourceAddress,
                receivedAt: Date(),
                printerName: configuration.printerName
            )
        }
        resetSpoolBuffers()

        return DispatchResult(
            replyFrame: GrayShareReplyHeader(opcode: replyOpcode, txID: txID, payloadLength: 0, errorCode: 0).encode(),
            committedJob: committed,
            shouldClose: false
        )
    }

    /// `0x0E` -> `0x0F` Write Spool Data Fork (`FUN_000016e6` / `192a` / `1b74`).
    ///
    /// Authentic `Printer Share` v1.1.3 wire layout (`FUN_000016e6` `0x8b2(..., 10, 0)`):
    /// `[spoolJobToken: u32][modeFlag: u8][pad: u8][byteCount: u32][data: byteCount bytes]`.
    /// Also accepts compact `[spoolJobToken: u32][rawBytes...]` if `byteCount` header is absent.
    private mutating func handleWriteDataFork(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 4 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidSpoolJob)
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidSpoolToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidSpoolJob)
        }

        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword)
        }

        if payload.count >= 10 {
            let rawDeclared = readBE32(payload, at: s + 6)
            let remainingAfterHeader = payload.count - 10
            // Use `Int(exactly:)` so wire lengths >= 0x8000_0000 never trap on 32-bit WASI.
            if let declaredCount = Int(exactly: rawDeclared), declaredCount == remainingAfterHeader {
                dataFork.append(payload[(s + 10)..<payload.endIndex])
                return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError)
            }
        }
        // Fallback: raw bytes directly following 4-byte jobToken
        dataFork.append(payload[(s + 4)..<payload.endIndex])
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError)
    }

    /// `0x10` -> `0x11` Get Driver Resource (`FUN_00000b16`).
    /// Request (10B): `[jobToken: u32][resType: 4B][resID: i16]`.
    /// Reply: `[byteCount: u32][rawResourceBytes...]`, or `errorCode = -192` (`resNotFound`) + `0`.
    private func handleGetDriverResource(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 10 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword, payload: zero4())
        }

        let resType = readBE32(payload, at: s + 4)
        let resID = Int16(bitPattern: readBE16(payload, at: s + 8))
        if let match = configuration.driverResources.first(where: { $0.rawType == resType && $0.id == resID }) {
            var body = Data(capacity: 4 + match.data.count)
            appendBE32(UInt32(match.data.count), to: &body)
            body.append(match.data)
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError, payload: body)
        }
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.resourceNotFound, payload: zero4())
    }

    /// `0x12` -> `0x13` Count / Check Resource (`FUN_00000f9a`).
    /// Request (8B): `[jobToken: u32][resType: 4B]`. Reply (4B): `[count: u32]`.
    private func handleCountResource(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 8 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken, payload: zero4())
        }
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword, payload: zero4())
        }

        let resType = readBE32(payload, at: s + 4)
        let count = UInt32(configuration.driverResources.filter { $0.rawType == resType }.count)
        var body = Data(capacity: 4)
        appendBE32(count, to: &body)
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError, payload: body)
    }

    /// `0x14` -> `0x15` Send Named Resource / Profile (`FUN_0000111a`).
    /// Request (12B header + two handles): `[jobToken: u32][len1: u32][len2: u32][buf1: len1 B][buf2: len2 B]`.
    private mutating func handleSendNamedResource(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 12 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidSpoolToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidJobToken)
        }
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword)
        }

        let rawLen1 = readBE32(payload, at: s + 4)
        let rawLen2 = readBE32(payload, at: s + 8)
        let buf1Start = s + 12
        let remaining = payload.endIndex - buf1Start
        // Validate in 32-bit-safe subtraction form so wire lengths >= 0x8000_0000 never trap on WASI.
        guard let len1 = Int(exactly: rawLen1),
              let len2 = Int(exactly: rawLen2),
              len1 <= remaining,
              len2 <= remaining - len1 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.prematureEOM)
        }
        let primary = Data(payload[buf1Start..<(buf1Start + len1)])
        let secondary = Data(payload[(buf1Start + len1)..<(buf1Start + len1 + len2)])
        namedResources.append(GrayShareNamedResource(primaryData: primary, secondaryData: secondary))
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError)
    }

    /// `0x16` -> `0x17` Add Resource to Spool File (`FUN_00000d86`).
    /// Request (16B header + bytes):
    /// `[jobToken: u32][resType: 4B][resID: i16][useIDFlag: u16][byteCount: u32][rawBytes...]`.
    private mutating func handleAddSpoolResource(txID: UInt32, payload: Data, replyOpcode: GrayShareOpcode) -> DispatchResult {
        guard payload.count >= 16 else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidSpoolJob)
        }
        let s = payload.startIndex
        let token = readBE32(payload, at: s)
        guard isValidSpoolToken(token) else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.invalidSpoolJob)
        }
        guard isAuthenticated else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.badPassword)
        }

        let rawType = readBE32(payload, at: s + 4)
        let requestedID = Int16(bitPattern: readBE16(payload, at: s + 8))
        let useIDFlag = readBE16(payload, at: s + 10)
        let rawByteCount = readBE32(payload, at: s + 12)
        let dataStart = s + 16
        let remaining = payload.endIndex - dataStart
        // Validate via `Int(exactly:)` and subtraction so wire lengths >= 0x8000_0000 never trap on WASI.
        guard let byteCount = Int(exactly: rawByteCount), byteCount <= remaining else {
            return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.prematureEOM)
        }

        // Per `FUN_00000d86` (`0x0f1a..0x0f4e`): if `useIDFlag == 0`, allocate a unique resource ID (`_Unique1ID`).
        let assignedID: Int16
        if useIDFlag != 0 {
            assignedID = requestedID
        } else {
            assignedID = nextAutoResourceID
            nextAutoResourceID = nextAutoResourceID &+ 1
        }

        let resData = Data(payload[dataStart..<(dataStart + byteCount)])
        spoolResources.append(GrayShareSpoolResource(rawType: rawType, id: assignedID, data: resData))
        return makeReply(opcode: replyOpcode, txID: txID, errorCode: GrayShareErrorCode.noError)
    }

    // MARK: - Helpers

    private mutating func allocateJobToken() -> UInt32 {
        let token = tokenGenerator == 0 ? 1 : tokenGenerator
        tokenGenerator = token &+ 1
        if tokenGenerator == 0 { tokenGenerator = 1 }
        return token
    }

    private func isValidToken(_ token: UInt32) -> Bool {
        token != 0 && token == activeJobToken
    }

    private func isValidSpoolToken(_ token: UInt32) -> Bool {
        guard token != 0 else { return false }
        if let activeSpoolToken, token == activeSpoolToken {
            return true
        }
        return token == activeJobToken
    }

    private mutating func resetSpoolBuffers() {
        activeSpoolToken = nil
        spooledBytes = 0
        dataFork.removeAll(keepingCapacity: false)
        spoolResources.removeAll(keepingCapacity: false)
        namedResources.removeAll(keepingCapacity: false)
    }

    private mutating func resetJobState() {
        activeJobToken = nil
        resetSpoolBuffers()
        username = nil
    }

    private func makeReply(
        opcode: GrayShareOpcode,
        txID: UInt32,
        errorCode: Int16,
        payload: Data = Data()
    ) -> DispatchResult {
        var frame = GrayShareReplyHeader(
            opcode: opcode,
            txID: txID,
            payloadLength: UInt32(payload.count),
            errorCode: errorCode
        ).encode()
        frame.append(payload)
        return DispatchResult(replyFrame: frame)
    }

    private func zero4() -> Data {
        Data([0, 0, 0, 0])
    }
}

// MARK: - GrayShare ADSP Server Actor

/// Authentic Classic Mac OS GrayShare / Color StyleWriter ADSP server implementing
/// `Printer Share` v1.1.3 (`CODE 13` ADSP Connection Listener + `CODE 12` 12-opcode RPC).
///
/// Advertises the spaceless Classic Mac NBP entity types (`"ColorStyleWriter2400"`,
/// `"StyleWriter1200"`, `"ColorStyleWriterPro"`) on an ``ADSPListener``, accepts incoming
/// StyleWriter client ADSP sessions, executes the 12-opcode RPC (`0x00..0x17`), and delivers
/// committed dual-fork QuickDraw `strm` spool jobs to `onJobReceived`.
public actor GrayShareServer {
    private enum Mode {
        case node(AppleTalkNode)
        case standalone(io: any AppleTalkDatagramIO, interface: String, preferredAddress: AppleTalkAddress?, ownsIO: Bool)
        case multiplexed(listenerIO: any AppleTalkDatagramIO, listenerAddress: AppleTalkAddress)
    }

    public let configuration: GrayShareServerConfiguration
    private let mode: Mode
    private let onJobReceived: (@Sendable (GrayShareSpoolJob) async -> Void)?

    private var listener: ADSPListener?
    private var boundAddress: AppleTalkAddress?
    private var learnedLocalZone: String?
    private var standaloneMux: PAPSocketMux?
    private var standaloneReaderTask: Task<Void, Never>?
    private var acceptTask: Task<Void, Never>?
    private var sessionTasks: [UUID: Task<Void, Never>] = [:]
    private let deliveries = PrintJobDeliveries()
    private var isRunning = false
    private var nextTokenSeed: UInt32 = 0x4753_0001

    /// Create a GrayShare server running on an ``AppleTalkNode`` (allocates a socket, registers
    /// spaceless NBP types on the node's NIS, and opens an ``ADSPListener``).
    public init(
        node: AppleTalkNode,
        configuration: GrayShareServerConfiguration = GrayShareServerConfiguration(),
        onJobReceived: (@Sendable (GrayShareSpoolJob) async -> Void)? = nil
    ) {
        self.mode = .node(node)
        self.configuration = configuration
        self.onJobReceived = onJobReceived
    }

    /// Create a standalone GrayShare server over an ``AppleTalkDatagramIO``.
    public init(
        io: any AppleTalkDatagramIO,
        interface: String,
        localAddress: AppleTalkAddress? = nil,
        ownsIO: Bool = true,
        configuration: GrayShareServerConfiguration = GrayShareServerConfiguration(),
        onJobReceived: (@Sendable (GrayShareSpoolJob) async -> Void)? = nil
    ) {
        self.mode = .standalone(io: io, interface: interface, preferredAddress: localAddress, ownsIO: ownsIO)
        self.configuration = configuration
        self.onJobReceived = onJobReceived
    }

    /// Internal initializer used by ``PAPMultiPrinterServer`` when multiplexing a GrayShare
    /// ADSP listener alongside PAP printers over a single shared ``AppleTalkDatagramIO``.
    internal init(
        multiplexedListenerIO: any AppleTalkDatagramIO,
        listenerAddress: AppleTalkAddress,
        configuration: GrayShareServerConfiguration,
        onJobReceived: (@Sendable (GrayShareSpoolJob) async -> Void)?
    ) {
        self.mode = .multiplexed(listenerIO: multiplexedListenerIO, listenerAddress: listenerAddress)
        self.configuration = configuration
        self.onJobReceived = onJobReceived
    }

    /// Bound AppleTalk listening socket address (`net.node.socket`), once started.
    public var listeningAddress: AppleTalkAddress? { boundAddress }

    private var isStarting = false
    private var lifecycleGeneration: UInt64 = 0

    /// Start the ADSP Connection Listener, register spaceless GrayShare NBP names, and
    /// begin accepting Color StyleWriter / StyleWriter 1200 client sessions.
    @discardableResult
    public func start() async throws -> AppleTalkAddress {
        guard !isRunning else {
            return boundAddress ?? AppleTalkAddress(network: 0, node: 0, socket: configuration.listenerSocket)
        }
        guard !isStarting else {
            throw PAPError.alreadyConnected
        }
        isStarting = true
        lifecycleGeneration &+= 1
        let gen = lifecycleGeneration
        defer {
            if lifecycleGeneration == gen {
                isStarting = false
            }
        }

        let adspListener: ADSPListener
        switch mode {
        case .node(let node):
            let socket = try await node.openSocket()
            guard lifecycleGeneration == gen else {
                await socket.close()
                throw CancellationError()
            }
            let fittedName = NBPNameMatcher.fitted(configuration.printerName)
            do {
                for nbpType in configuration.allAdvertisedNBPTypes {
                    try socket.registerNBPName(
                        object: fittedName,
                        type: nbpType,
                        zone: configuration.zone
                    )
                }
            } catch {
                await socket.close()
                throw error
            }
            adspListener = await ADSPListener.listen(
                on: socket,
                configuration: configuration.adspConfiguration,
                ownsIO: true
            )
            guard lifecycleGeneration == gen else {
                await adspListener.close()
                throw CancellationError()
            }
            self.boundAddress = socket.address

        case .standalone(let io, let interface, let preferredAddress, let ownsIO):
            if ownsIO {
                try await io.open(interface: interface, promiscuous: true)
            }
            guard lifecycleGeneration == gen else {
                if ownsIO { await io.close() }
                throw CancellationError()
            }
            let acquired: AppleTalkAddress
            if let preferred = preferredAddress {
                try await io.setLocalAddress(network: preferred.network, node: preferred.node)
                acquired = preferred
            } else {
                let (addr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: interface,
                    io: io,
                    replySocket: configuration.listenerSocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )
                acquired = addr
                self.learnedLocalZone = discovery.myZone
            }
            guard lifecycleGeneration == gen else {
                if ownsIO { await io.close() }
                throw CancellationError()
            }
            let listenAddr = AppleTalkAddress(
                network: acquired.network,
                node: acquired.node,
                socket: configuration.listenerSocket
            )
            let mux = PAPSocketMux(io: io)
            let muxedIO = mux.bindFixedSocket(configuration.listenerSocket)
            self.standaloneMux = mux
            self.boundAddress = listenAddr

            adspListener = await ADSPListener.listen(
                on: muxedIO,
                localSocket: configuration.listenerSocket,
                configuration: configuration.adspConfiguration,
                ownsIO: true
            )
            guard lifecycleGeneration == gen else {
                await adspListener.close()
                mux.closeAll()
                self.standaloneMux = nil
                if ownsIO { await io.close() }
                throw CancellationError()
            }

            standaloneReaderTask = Task { [weak self] in
                guard let self else { return }
                await self.runStandaloneReaderLoop(io: io, listenAddr: listenAddr, mux: mux)
            }

        case .multiplexed(let listenerIO, let listenerAddress):
            adspListener = await ADSPListener.listen(
                on: listenerIO,
                localSocket: listenerAddress.socket,
                configuration: configuration.adspConfiguration,
                ownsIO: true
            )
            guard lifecycleGeneration == gen else {
                await adspListener.close()
                throw CancellationError()
            }
            self.boundAddress = listenerAddress
        }

        self.listener = adspListener
        self.isRunning = true

        acceptTask = Task { [weak self] in
            guard let self else { return }
            await self.runAcceptLoop(listener: adspListener)
        }

        let bound = boundAddress!
        grayShareLogger.info(
            "GrayShareServer '\(configuration.printerName):\(configuration.nbpType)@\(configuration.zone)' listening (ADSP) on \(bound.network).\(bound.node).\(bound.socket)"
        )
        return bound
    }

    /// Stop the GrayShare ADSP server, cancel active sessions, and release sockets.
    ///
    /// Returns once the jobs that clients had committed are delivered.
    public func stop() async {
        lifecycleGeneration &+= 1
        isStarting = false
        guard isRunning || listener != nil else { return }
        isRunning = false

        acceptTask?.cancel()
        acceptTask = nil

        standaloneReaderTask?.cancel()
        standaloneReaderTask = nil

        let tasks = Array(sessionTasks.values)
        sessionTasks.removeAll()
        for t in tasks {
            t.cancel()
        }

        await listener?.close()
        listener = nil
        await deliveries.finishAll()

        standaloneMux?.closeAll()
        standaloneMux = nil

        if case .standalone(let io, _, _, let ownsIO) = mode, ownsIO {
            await io.close()
        }
        boundAddress = nil
    }

    // MARK: - Accept & Session Loops

    private func runAcceptLoop(listener: ADSPListener) async {
        while !Task.isCancelled && isRunning {
            let conn: ADSPConnection
            do {
                conn = try await listener.accept()
            } catch {
                break
            }

            guard !Task.isCancelled && isRunning else {
                await conn.close()
                break
            }

            guard sessionTasks.count < configuration.maxSessions else {
                grayShareLogger.warning("GrayShareServer refusing connection: \(configuration.maxSessions) sessions already open")
                Task { await conn.close() }
                continue
            }

            let sessionID = UUID()
            let seed = nextTokenSeed
            nextTokenSeed = nextTokenSeed &+ 0x0100
            if nextTokenSeed == 0 { nextTokenSeed = 1 }

            let task = Task { [weak self] in
                guard let self else { return }
                await self.runSession(id: sessionID, connection: conn, initialToken: seed)
            }
            sessionTasks[sessionID] = task
        }
    }

    private func runSession(id: UUID, connection: ADSPConnection, initialToken: UInt32) async {
        let peerAddr = await connection.remoteAddress ?? AppleTalkAddress(network: 0, node: 0, socket: 0)
        var handler = GrayShareSessionHandler(
            configuration: configuration,
            sourceAddress: peerAddr,
            initialJobToken: initialToken
        )

        do {
            while !Task.isCancelled && isRunning {
                guard let message = try await Self.readEOMMessage(from: connection) else {
                    break
                }
                guard let result = handler.handleMessage(message) else {
                    break
                }
                var delivery: Task<Void, Never>?
                if let committed = result.committedJob, let callback = onJobReceived {
                    // The reply tells the client that the job is printed, so its delivery starts first.
                    delivery = deliveries.start { await callback(committed) }
                }
                try await connection.send(result.replyFrame, eom: true)
                await delivery?.value
                if result.shouldClose {
                    try? await connection.flush()
                    // Allow the Classic Mac GrayShare client to process `0x03` Close Reply and
                    // initiate ADSP teardown cleanly before sending server-side Close Advice.
                    try? await Task.sleep(for: .milliseconds(150))
                    break
                }
            }
        } catch {
            grayShareLogger.debug("GrayShare session \(id) ended: \(error)")
        }

        await connection.close()
        sessionTasks.removeValue(forKey: id)
    }

    /// Read one complete EOM-delimited ADSP RPC message from `connection`.
    internal static func readEOMMessage(from connection: ADSPConnection) async throws -> Data? {
        var buffer = Data()
        while true {
            guard let chunk = try await connection.receive() else {
                return buffer.isEmpty ? nil : buffer
            }
            buffer.append(chunk.data)
            if buffer.count > GrayShareConstants.maxRPCMessageSize {
                return nil
            }
            if chunk.eom {
                return buffer
            }
        }
    }

    // MARK: - Standalone NBP & DDP Routing

    private func runStandaloneReaderLoop(
        io: any AppleTalkDatagramIO,
        listenAddr: AppleTalkAddress,
        mux: PAPSocketMux
    ) async {
        while !Task.isCancelled && isRunning {
            do {
                if let datagram = try await io.readDDP() {
                    let isNBPLookupForLocalNet = datagram.destinationNode == 0x00
                        && (datagram.destinationNet == listenAddr.network || datagram.destinationNet == 0)
                        && datagram.protocolType == DDPConstants.protocolNBP
                        && datagram.destinationSocket == NBPConstants.nisSocket
                    let isForUs = datagram.destinationNode == listenAddr.node
                        || datagram.destinationNode == 0xFF
                        || isNBPLookupForLocalNet
                    guard isForUs else { continue }
                    let isOwnEcho = datagram.sourceNode == listenAddr.node
                        && (datagram.sourceNet == listenAddr.network || datagram.sourceNet == 0)
                    if isOwnEcho { continue }

                    if datagram.protocolType == DDPConstants.protocolNBP,
                       datagram.destinationSocket == NBPConstants.nisSocket {
                        await handleStandaloneNBP(datagram, io: io, listenAddr: listenAddr)
                    } else {
                        _ = mux.route(datagram)
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(5))
                }
            } catch is CancellationError {
                break
            } catch AppleTalkIOError.deviceClosed {
                break
            } catch {
                if isRunning {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
    }

    private func handleStandaloneNBP(
        _ datagram: AppleTalkDatagram,
        io: any AppleTalkDatagramIO,
        listenAddr: AppleTalkAddress
    ) async {
        var payload = datagram.payload
        guard !payload.isEmpty else { return }
        let nbpFunc = payload[payload.startIndex] >> 4
        let isForwarded = (nbpFunc == NBPConstants.fwdReq)
        if isForwarded {
            var normalized = Data(payload)
            normalized[0] = (NBPConstants.lookup << 4) | (normalized[0] & 0x0F)
            payload = normalized
        }
        guard let (id, req) = NBPParser.parseLookupRequest(payload) else { return }
        let name = NBPNameMatcher.fitted(configuration.printerName)
        let zoneMatches: Bool
        if io.isNonExtendedLocalTalk || (isForwarded && (configuration.zone.isEmpty || configuration.zone == "*")) {
            // Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-7 & Ch. 7 p. 7-11: non-extended LocalTalk
            // transports and router-forwarded FwdReq packets accept any zone in incoming NBP LkUp.
            zoneMatches = true
        } else {
            zoneMatches = AppleTalkNameCodec.matchesNBPZone(
                pattern: req.zone,
                entityZone: configuration.zone,
                localZone: learnedLocalZone
            )
        }
        let matchingTypes = configuration.allAdvertisedNBPTypes.filter {
            AppleTalkNameCodec.matchesNBPField(pattern: req.type, value: $0)
        }
        guard AppleTalkNameCodec.matchesNBPField(pattern: req.object, value: name),
              !matchingTypes.isEmpty,
              zoneMatches else {
            return
        }
        let tuples = matchingTypes.map { matchedType in
            NBPTuple(
                network: listenAddr.network,
                node: listenAddr.node,
                socket: listenAddr.socket,
                object: name,
                type: matchedType,
                zone: "*"
            )
        }
        let reply = NBPBuilder.lookupReplyPacket(id: id, tuples: tuples)
        guard let requester = NBPParser.replyAddress(for: req, in: datagram) else { return }
        // A requester on our own link is answered at its hardware address, like the other servers do.
        if let local = io as? LocalAppleTalkService,
           requester.network == datagram.sourceNet || requester.network == 0,
           requester.node == datagram.sourceNode,
           let mac = datagram.linkSource {
            try? await local.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply,
                replyingTo: mac
            )
        } else {
            try? await io.sendDDP(
                destination: requester,
                sourceSocket: NBPConstants.nisSocket,
                protocolType: DDPConstants.protocolNBP,
                payload: reply
            )
        }
    }
}

// MARK: - GrayShare ADSP Client (For Loopback Testing & Interop)

/// Errors thrown by ``GrayShareClient``.
public enum GrayShareClientError: Error, Sendable, Equatable {
    case notConnected
    case malformedReply
    case serverError(Int16)
}

/// Reply returned by ``GrayShareClient/open()`` (opcode `0x01`).
public struct GrayShareOpenReply: Equatable, Sendable {
    public let version: UInt16
    public let jobToken: UInt32
    public let passwordRequired: Bool
}

/// Lightweight ADSP client speaking the authentic 12-opcode Classic Mac GrayShare RPC
/// (`0x00..0x17`) to a ``GrayShareServer`` or real Mac OS `Printer Share` host.
public actor GrayShareClient {
    private let connection: ADSPConnection
    private var nextTxID: UInt32 = 1

    /// Open an ADSP connection to a GrayShare printer on `node`.
    public static func connect(
        to destination: AppleTalkAddress,
        using node: AppleTalkNode,
        configuration: ADSPConfiguration = .standard
    ) async throws -> GrayShareClient {
        let conn = try await ADSPConnection.connect(
            to: destination,
            using: node,
            configuration: configuration
        )
        return GrayShareClient(connection: conn)
    }

    public init(connection: ADSPConnection) {
        self.connection = connection
    }

    /// Opcode `0x00` -> `0x01`: Open / Hello session.
    public func open() async throws -> GrayShareOpenReply {
        let (hdr, body) = try await rpc(opcode: .openRequest, payload: Data())
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
        guard body.count >= 8 else { throw GrayShareClientError.malformedReply }
        let s = body.startIndex
        return GrayShareOpenReply(
            version: readBE16(body, at: s),
            jobToken: readBE32(body, at: s + 2),
            passwordRequired: body[s + 6] != 0
        )
    }

    /// Opcode `0x04` -> `0x05`: Authenticate with Lehmer LCG XOR-scrambled password.
    public func authenticate(jobToken: UInt32, username: String, password: String) async throws {
        var payload = Data(capacity: 70)
        appendBE32(jobToken, to: &payload)
        payload.append(encodePascalStr32(username))
        let plainPass = encodePascalStr32(password)
        payload.append(GraySharePasswordCipher.transform(plainPass, seed: jobToken))
        let (hdr, _) = try await rpc(opcode: .authenticateRequest, payload: payload)
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
    }

    /// Opcode `0x06` -> `0x07`: Query printer capability selector.
    public func queryCapability(jobToken: UInt32, selector: UInt32) async throws -> UInt32 {
        var payload = Data(capacity: 8)
        appendBE32(jobToken, to: &payload)
        appendBE32(selector, to: &payload)
        let (hdr, body) = try await rpc(opcode: .queryCapabilityRequest, payload: payload)
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
        guard body.count >= 4 else { throw GrayShareClientError.malformedReply }
        return readBE32(body, at: body.startIndex)
    }

    /// Opcode `0x0A` -> `0x0B`: Get printer status word.
    public func getStatus(jobToken: UInt32) async throws -> UInt32 {
        var payload = Data(capacity: 4)
        appendBE32(jobToken, to: &payload)
        let (hdr, body) = try await rpc(opcode: .getStatusRequest, payload: payload)
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
        guard body.count >= 4 else { throw GrayShareClientError.malformedReply }
        return readBE32(body, at: body.startIndex)
    }

    /// Opcode `0x0E` -> `0x0F`: Write bytes to the spool file data fork (authentic 10-byte sub-header).
    public func writeDataFork(jobToken: UInt32, data: Data, modeFlag: UInt8 = 0) async throws {
        var payload = Data(capacity: 10 + data.count)
        appendBE32(jobToken, to: &payload)
        payload.append(modeFlag)
        payload.append(0)
        appendBE32(UInt32(data.count), to: &payload)
        payload.append(data)
        let (hdr, _) = try await rpc(opcode: .writeDataForkRequest, payload: payload)
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
    }

    /// Opcode `0x16` -> `0x17`: Add a resource to the spool file resource fork.
    public func addSpoolResource(
        jobToken: UInt32,
        type: String,
        id: Int16,
        useExplicitID: Bool = true,
        data: Data
    ) async throws {
        var payload = Data(capacity: 16 + data.count)
        appendBE32(jobToken, to: &payload)
        appendBE32(fourCharToUInt32(type), to: &payload)
        appendBE16(UInt16(bitPattern: id), to: &payload)
        appendBE16(useExplicitID ? 1 : 0, to: &payload)
        appendBE32(UInt32(data.count), to: &payload)
        payload.append(data)
        let (hdr, _) = try await rpc(opcode: .addSpoolResourceRequest, payload: payload)
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
    }

    /// Opcode `0x0C` -> `0x0D`: Commit (`cancel == false`) or cancel (`cancel == true`) the spool job.
    ///
    /// Wire layout per `Printer Share` v1.1.3 `FUN_00001508 @ 0x160e` (`docs/reverse-engineering/05-printers.md`):
    /// `[spoolJobToken: u32][cancelFlag: u8][pad: u8]` (cancel flag is a 1-byte `char` at offset `+4`,
    /// followed by a 68k struct alignment pad byte at offset `+5`).
    public func commitJob(jobToken: UInt32, cancel: Bool = false) async throws {
        var payload = Data(capacity: 6)
        appendBE32(jobToken, to: &payload)
        payload.append(cancel ? 1 : 0)
        payload.append(0)
        let (hdr, _) = try await rpc(opcode: .commitJobRequest, payload: payload)
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
    }

    /// Opcode `0x02` -> `0x03`: Close the GrayShare session and ADSP connection.
    public func closeSession(jobToken: UInt32) async throws {
        var payload = Data(capacity: 4)
        appendBE32(jobToken, to: &payload)
        let (hdr, _) = try await rpc(opcode: .closeRequest, payload: payload)
        await connection.close()
        guard hdr.errorCode == 0 else { throw GrayShareClientError.serverError(hdr.errorCode) }
    }

    /// Close the underlying ADSP connection directly.
    public func close() async {
        await connection.close()
    }

    /// Send a raw GrayShare RPC request and receive its EOM-delimited reply.
    public func rpc(opcode: GrayShareOpcode, payload: Data) async throws -> (GrayShareReplyHeader, Data) {
        let txID = nextTxID
        nextTxID &+= 1
        var request = GrayShareRequestHeader(
            opcode: opcode,
            txID: txID,
            payloadLength: UInt32(payload.count)
        ).encode()
        request.append(payload)
        try await connection.send(request, eom: true)

        guard let replyFrame = try await GrayShareServer.readEOMMessage(from: connection),
              let replyHeader = GrayShareReplyHeader.decode(replyFrame) else {
            throw GrayShareClientError.malformedReply
        }
        let bodyStart = replyFrame.index(replyFrame.startIndex, offsetBy: GrayShareConstants.replyHeaderSize)
        return (replyHeader, Data(replyFrame[bodyStart..<replyFrame.endIndex]))
    }
}

// MARK: - Big-Endian & Mac Pascal Str32 Helpers

private func appendBE16(_ value: UInt16, to data: inout Data) {
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func appendBE32(_ value: UInt32, to data: inout Data) {
    data.append(UInt8((value >> 24) & 0xFF))
    data.append(UInt8((value >> 16) & 0xFF))
    data.append(UInt8((value >> 8) & 0xFF))
    data.append(UInt8(value & 0xFF))
}

private func readBE16(_ data: Data, at index: Data.Index) -> UInt16 {
    (UInt16(data[index]) << 8) | UInt16(data[index + 1])
}

private func readBE32(_ data: Data, at index: Data.Index) -> UInt32 {
    (UInt32(data[index]) << 24)
        | (UInt32(data[index + 1]) << 16)
        | (UInt32(data[index + 2]) << 8)
        | UInt32(data[index + 3])
}

private func fourCharToUInt32(_ code: String) -> UInt32 {
    var bytes = Array(AppleTalkNameCodec.encode(code, maxBytes: 4))
    while bytes.count < 4 { bytes.append(0x20) } // space-pad short Mac OSTypes like "Rgn "
    return (UInt32(bytes[0]) << 24)
        | (UInt32(bytes[1]) << 16)
        | (UInt32(bytes[2]) << 8)
        | UInt32(bytes[3])
}

private func uint32ToFourChar(_ value: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((value >> 24) & 0xFF),
        UInt8((value >> 16) & 0xFF),
        UInt8((value >> 8) & 0xFF),
        UInt8(value & 0xFF),
    ]
    return AppleTalkNameCodec.decode(Data(bytes))
}

/// Encode a Swift String into a fixed 33-byte Mac OS `Str32` buffer (`[len <= 32][MacRoman][zero-pad]`).
internal func encodePascalStr32(_ value: String) -> Data {
    let encoded = AppleTalkNameCodec.encode(value, maxBytes: 32)
    var out = Data(count: 33)
    out[0] = UInt8(encoded.count)
    for (i, b) in encoded.enumerated() {
        out[1 + i] = b
    }
    return out
}

/// Decode a Mac OS `Str32` buffer (`[len <= 32][MacRoman...]`).
internal func decodePascalStr32(_ block: Data) -> String? {
    guard !block.isEmpty else { return nil }
    let s = block.startIndex
    let len = Int(block[s])
    guard len <= 32, 1 + len <= block.count else { return nil }
    return AppleTalkNameCodec.decode(block[(s + 1)..<(s + 1 + len)])
}

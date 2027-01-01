// LPRProtocol.swift
// PAPProtocol
//
// RFC 1179 Line Printer Daemon (LPD / LPR) wire parser, control file parser,
// and deterministic session state machine.
//
// Specification references:
// - RFC 1179: Line Printer Daemon Protocol (L. McLaughlin III, August 1990)
//   - §3.1: Transport (TCP port 515; historical privileged client source ports 721–731)
//   - §5.1–§5.5: Daemon commands (0x01..0x05)
//   - §6.1–§6.3: Receive-job subcommands (0x01..0x03) and 1-octet 0x00 ACK framing
//   - §7.1–§7.29: Control file command lines (H, P, J, N, C, L, T, U, format codes)
// - Classic Mac OS 8.1 LaserWriter 8.5.1 (`PrintingLib` v8.5.1, `PCFSharedLib68K.pef`
//   SHA-256 `e58d6c1da78347d4dcffb8b9bee01fb212bfc1281a78a3cb166a7d60a4f2479c`):
//   drives MacTCP (`.IPP`) data-file-first (`0x03 <len> dfA...`) then control-file-second
//   (`0x02 <len> cfA...`), rejecting `dataLen == 0` in `OpenLPRPrinter` (`0x39b6`).
//   Because `myTCPWriteSyncCompletionRoutine` (`0x788c`) blindly credits requested `wds[0].length`,
//   a guest shortfall (e.g. PR #142 capture: `314071` data bytes ending in `%%EO\r` + `0x00`
//   = `314072` vs declared `314073`) still transmits the RFC 1179 §6.3 `0x00` terminator and
//   blocks in `send_LPRHandshake(conn, 1)` (`0x4afa`) awaiting the server's `0x00` ACK.
// - Later Apple LaserWriter 8.6+ / OS X LPR streaming clients may also send byte count `0`
//   (`0x03 0 <name>\n`) and signal completion via TCP write half-close (EOF).

public import Foundation
import Utilities

// MARK: - Constants

/// Protocol constants and resource-safety bounds for RFC 1179 Line Printer Daemon (LPD / LPR).
///
/// Per RFC 1179 §3.1, the LPD daemon listens on TCP port `515` (`printer`).
/// Per RFC 1179 §5–§6, every command/subcommand/file acknowledgment is a single octet:
/// `0x00` indicates success (ACK), while any non-zero octet indicates an error (NAK).
public enum LPRConstants {
    /// Well-known TCP port for the Line Printer Daemon protocol (RFC 1179 §3.1: port 515).
    public static let defaultPort: UInt16 = 515
    /// Positive single-octet acknowledgment byte sent after accepted commands and files (RFC 1179 §5–§6).
    public static let ackByte: UInt8 = 0x00
    /// Negative single-octet error byte sent on malformed commands, oversized files, or bad terminators (RFC 1179 §5–§6).
    public static let nakByte: UInt8 = 0x01
    /// Default safety cap on RFC 1179 §6.2 control file size (1 MiB) to bound per-connection memory.
    public static let defaultMaxControlFileBytes: Int = 1 * 1024 * 1024
    /// Default safety cap on RFC 1179 §6.3 data file size (256 MiB) for large Classic Mac PostScript jobs.
    public static let defaultMaxDataFileBytes: Int = 256 * 1024 * 1024
    /// Default safety cap on an LF-terminated RFC 1179 §5/§6 command line (4 KiB).
    public static let defaultMaxCommandLineBytes: Int = 4096
    /// Maximum tolerated byte shortfall on a fixed-length RFC 1179 §6.2/§6.3 transfer when the
    /// client has already sent the trailing `0x00` terminator and gone idle or closed TCP.
    ///
    /// Covers Classic Mac OS 8.1 LaserWriter 8.5.1 (`PCFSharedLib68K.pef`) fixed-length shortfalls
    /// where `myTCPWriteSyncCompletionRoutine` (`0x788c`) credits requested `wds[0].length` even
    /// when 1–2 bytes were dropped prior to `send_LPRHandshake(conn, 1)` (`0x4afa`) sending `0x00`
    /// (observed live in PR #142: `314071` data bytes ending in `%%EO\r` + `0x00` = `314072` vs
    /// declared `314073`, i.e. 2 wire bytes short of `expectedBytes + 1`).
    public static let defaultMaxShortfallBytes: Int = 4
    /// Default idle grace timeout (in seconds) before committing a fixed-length shortfall transfer
    /// whose trailing `0x00` terminator and PostScript/control-file boundary have already arrived.
    ///
    /// Short enough that Classic Mac OS 8.1 `PCFSharedLib68K` `tcpip_ReadDataSync(1)` (`0x4afa`)
    /// unblocks promptly and transmits its follow-up §6.2 control file, yet long enough to never
    /// preempt normal chunked LAN/WAN writes (`0x1000`-byte `FSRead` bursts in `GenericSyncDownloadPSFile`).
    public static let defaultShortfallIdleTimeoutSeconds: Double = 2.0
}

// MARK: - Daemon Commands (RFC 1179 Section 5)

/// Top-level RFC 1179 §5 daemon commands sent immediately after TCP connection establishment.
///
/// Wire format (RFC 1179 §5):
/// ```
/// +--------+---------+-----+
/// | Opcode | Operands| LF  |
/// | (1 B)  | (ASCII) |0x0A |
/// +--------+---------+-----+
/// ```
/// Each command starts with a 1-byte binary opcode (`0x01`–`0x05`), followed immediately by
/// whitespace-delimited ASCII/MacRoman operands and terminated by ASCII LF (`0x0A`).
public enum LPRDaemonCommand: Equatable, Sendable {
    /// RFC 1179 §5.1 (`0x01 <queue>\n`) — Print any waiting jobs in `<queue>`.
    case printWaitingJobs(queue: String)
    /// RFC 1179 §5.2 (`0x02 <queue>\n`) — Receive a printer job into `<queue>` (enters §6 subcommand loop).
    case receiveJob(queue: String)
    /// RFC 1179 §5.3 (`0x03 <queue>[ <list>]\n`) — Send short-form queue state (responds with text + EOF).
    case sendQueueStateShort(queue: String, list: [String])
    /// RFC 1179 §5.4 (`0x04 <queue>[ <list>]\n`) — Send long-form queue state (responds with text + EOF).
    case sendQueueStateLong(queue: String, list: [String])
    /// RFC 1179 §5.5 (`0x05 <queue> <agent>[ <list>]\n`) — Remove jobs submitted by `<agent>`.
    case removeJobs(queue: String, agent: String, list: [String])

    /// Parse an LF-stripped RFC 1179 §5 daemon command line.
    ///
    /// Tolerates a trailing CR (`0x0D`) before the LF for non-Unix clients that emit CRLF.
    /// Returns `nil` if the line is empty or begins with an unrecognized opcode outside `0x01`–`0x05`.
    public static func parse(_ line: Data) -> LPRDaemonCommand? {
        var bytes = line
        // Tolerate CRLF line endings from legacy Windows/Mac LPR clients by stripping trailing CR (0x0D).
        if bytes.last == 0x0D {
            bytes = bytes.dropLast()
        }
        // Byte 0 is the binary daemon command opcode (RFC 1179 §5.1–§5.5).
        guard let opcode = bytes.first else { return nil }
        let restData = bytes.dropFirst()
        let rest = decodeLPRText(Data(restData))

        switch opcode {
        case 0x01:
            // RFC 1179 §5.1: 0x01 <Queue> LF — starts printing queued jobs.
            let queue = trimLPRWhitespace(rest)
            return .printWaitingJobs(queue: queue)

        case 0x02:
            // RFC 1179 §5.2: 0x02 <Queue> LF — switches session to §6 receive-job subcommands.
            let queue = trimLPRWhitespace(rest)
            return .receiveJob(queue: queue)

        case 0x03:
            // RFC 1179 §5.3: 0x03 <Queue> [SP <List>] LF — short queue listing (user/job filter list optional).
            let tokens = splitWhitespaceTokens(rest)
            let queue = tokens.first ?? ""
            let list = tokens.count > 1 ? Array(tokens.dropFirst()) : []
            return .sendQueueStateShort(queue: queue, list: list)

        case 0x04:
            // RFC 1179 §5.4: 0x04 <Queue> [SP <List>] LF — long queue listing (user/job filter list optional).
            let tokens = splitWhitespaceTokens(rest)
            let queue = tokens.first ?? ""
            let list = tokens.count > 1 ? Array(tokens.dropFirst()) : []
            return .sendQueueStateLong(queue: queue, list: list)

        case 0x05:
            // RFC 1179 §5.5: 0x05 <Queue> SP <Agent> [SP <List>] LF — remove matching jobs.
            let tokens = splitWhitespaceTokens(rest)
            let queue = tokens.first ?? ""
            let agent = tokens.count > 1 ? tokens[1] : ""
            let list = tokens.count > 2 ? Array(tokens.dropFirst(2)) : []
            return .removeJobs(queue: queue, agent: agent, list: list)

        default:
            return nil
        }
    }
}

// MARK: - Receive Job Subcommands (RFC 1179 Section 6)

/// RFC 1179 §6 subcommands exchanged after the server acknowledges `0x02 <queue>\n` (§5.2).
///
/// Wire format (RFC 1179 §6.1–§6.3):
/// ```
/// 0x01 LF                          — Abort job (§6.1)
/// 0x02 <Count> SP <Name> LF        — Receive control file (§6.2)
/// 0x03 <Count> SP <Name> LF        — Receive data file (§6.3)
/// ```
/// After the server sends `0x00` ACK for §6.2 or §6.3, the client transmits `<Count>` raw octets
/// followed by a single `0x00` octet (or, for Apple LaserWriter 8.5.1+ `Count == 0` streaming,
/// transmits raw octets until TCP write half-close / EOF).
public enum LPRReceiveSubcommand: Equatable, Sendable {
    /// RFC 1179 §6.1 (`0x01\n`) — Abort current job reception and discard buffered control/data files.
    case abortJob
    /// RFC 1179 §6.2 (`0x02 <count> <name>\n`) — Receive control file of `byteCount` octets named `fileName`.
    case receiveControlFile(byteCount: Int, fileName: String)
    /// RFC 1179 §6.3 (`0x03 <count> <name>\n`) — Receive data file (`byteCount == 0` streams until TCP EOF,
    /// per Apple LaserWriter 8.5.1+ / Mac OS 8.1–9 LPR streaming extension).
    case receiveDataFile(byteCount: Int, fileName: String)

    /// Parse an LF-stripped RFC 1179 §6 receive-job subcommand line.
    ///
    /// Tolerates a trailing CR (`0x0D`) and optional whitespace immediately following the opcode byte.
    /// Returns `nil` if the opcode is unknown, `<count>` is negative/non-numeric, or `<name>` is missing.
    public static func parse(_ line: Data) -> LPRReceiveSubcommand? {
        var bytes = line
        // Tolerate CRLF from non-Unix clients by stripping trailing CR (0x0D).
        if bytes.last == 0x0D {
            bytes = bytes.dropLast()
        }
        // Byte 0 is the binary subcommand opcode (RFC 1179 §6.1–§6.3).
        guard let opcode = bytes.first else { return nil }
        let restData = bytes.dropFirst()
        let rest = decodeLPRText(Data(restData))

        switch opcode {
        case 0x01:
            // RFC 1179 §6.1: Abort job takes no operands.
            return .abortJob

        case 0x02:
            // RFC 1179 §6.2: Receive control file (<Count> SP <Name>).
            guard let (count, name) = parseCountAndName(rest) else { return nil }
            return .receiveControlFile(byteCount: count, fileName: name)

        case 0x03:
            // RFC 1179 §6.3: Receive data file (<Count> SP <Name>; Count == 0 = stream-until-EOF).
            guard let (count, name) = parseCountAndName(rest) else { return nil }
            return .receiveDataFile(byteCount: count, fileName: name)

        default:
            return nil
        }
    }

    /// Split `<Count> SP <Name>` operands for RFC 1179 §6.2 and §6.3.
    ///
    /// Uses single-pass index splitting on ASCII space/tab rather than whitespace-splitting the entire
    /// line so filenames containing spaces remain intact. Rejects negative or non-integer counts.
    private static func parseCountAndName(_ text: String) -> (Int, String)? {
        let trimmed = trimLPRWhitespace(text)
        guard !trimmed.isEmpty else { return nil }
        // RFC 1179 §6.2/§6.3 separates decimal octet count and filename with SP (0x20); accept HTAB as well.
        guard let splitIdx = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return nil
        }
        let countToken = String(trimmed[..<splitIdx])
        let nameToken = trimLPRWhitespace(String(trimmed[splitIdx...]))
        // Verify ASCII decimal integer >= 0 (RFC 1179 §6.2/§6.3 octet count is unsigned decimal).
        guard let count = Int(countToken), count >= 0, !nameToken.isEmpty else {
            return nil
        }
        return (count, nameToken)
    }
}

// MARK: - Control File (RFC 1179 Section 7)

/// A single data-file printing directive parsed from an RFC 1179 §7 control file.
///
/// Corresponds to the lowercase print-file commands defined in RFC 1179 §7.17–§7.28
/// (for example `f` formatted text §7.19, `l` raw/pass-through §7.22, and `o` PostScript §7.24).
public struct LPRPrintDirective: Equatable, Sendable {
    /// RFC 1179 §7.17–§7.28 single-character format specifier (`'f'`, `'l'`, `'o'`, `'c'`, `'d'`,
    /// `'g'`, `'n'`, `'p'`, `'r'`, `'t'`, or `'v'`).
    public let format: Character
    /// Data file name operand matching the `<Name>` sent in RFC 1179 §6.3 (e.g. `"dfA001mac9"`).
    public let fileName: String

    /// Create a print directive pairing a format specifier with its target data file name.
    public init(format: Character, fileName: String) {
        self.format = format
        self.fileName = fileName
    }
}

/// Parsed RFC 1179 §7 control file (`cfA<nnn><host>`).
///
/// Wire format (RFC 1179 §7):
/// Each line begins with a single case-sensitive ASCII command code followed immediately (with no
/// separating space) by its operand and terminated by LF (`0x0A`):
/// - `C` (§7.1): Class for banner page (<= 31 octets)
/// - `H` (§7.2): Host name of originating machine (<= 31 octets; mandatory per RFC 1179 §7.2)
/// - `J` (§7.4): Job name for banner page (<= 99 octets)
/// - `L` (§7.5): Print banner page / banner user name (<= 31 octets)
/// - `N` (§7.7): Name of source file (<= 131 octets)
/// - `P` (§7.8): User identification (<= 31 octets; mandatory per RFC 1179 §7.8)
/// - `T` (§7.10): Title for `pr` formatting (<= 79 octets)
/// - `U` (§7.11): Unlink data file after printing
/// - `c`/`d`/`f`/`g`/`l`/`n`/`o`/`p`/`r`/`t`/`v` (§7.17–§7.28): Print data file directives
public struct LPRControlFile: Equatable, Sendable {
    /// RFC 1179 §7.2 (`H`) — Host name of the originating machine.
    public var host: String?
    /// RFC 1179 §7.8 (`P`) — User identification of the job owner.
    public var user: String?
    /// RFC 1179 §7.4 (`J`) — Job name for the banner page.
    public var jobName: String?
    /// RFC 1179 §7.7 (`N`) — Original source file name.
    public var sourceFileName: String?
    /// RFC 1179 §7.1 (`C`) — Class name for the banner page.
    public var className: String?
    /// RFC 1179 §7.5 (`L`) — User name printed on the banner page.
    public var bannerUser: String?
    /// RFC 1179 §7.10 (`T`) — Title string used by `pr` (`p` format, §7.25).
    public var prTitle: String?
    /// RFC 1179 §7.17–§7.28 print file directives (`f`, `l`, `o`, etc.) in file order.
    public var printDirectives: [LPRPrintDirective]
    /// RFC 1179 §7.11 (`U`) — Data file names to unlink after printing.
    public var unlinks: [String]
    /// All raw non-empty control file lines preserved in wire order for diagnostics.
    public var rawLines: [String]

    /// Create a parsed control file representation with optional metadata fields and directives.
    public init(
        host: String? = nil,
        user: String? = nil,
        jobName: String? = nil,
        sourceFileName: String? = nil,
        className: String? = nil,
        bannerUser: String? = nil,
        prTitle: String? = nil,
        printDirectives: [LPRPrintDirective] = [],
        unlinks: [String] = [],
        rawLines: [String] = []
    ) {
        self.host = host
        self.user = user
        self.jobName = jobName
        self.sourceFileName = sourceFileName
        self.className = className
        self.bannerUser = bannerUser
        self.prTitle = prTitle
        self.printDirectives = printDirectives
        self.unlinks = unlinks
        self.rawLines = rawLines
    }

    /// Complete set of RFC 1179 §7 lowercase print-file command codes:
    /// `c` (§7.17 CIF), `d` (§7.18 DVI), `f` (§7.19 formatted), `g` (§7.20 plot),
    /// `l` (§7.22 raw/leave control chars), `n` (§7.23 ditroff), `o` (§7.24 PostScript),
    /// `p` (§7.25 `pr`), `r` (§7.26 FORTRAN), `t` (§7.27 troff), `v` (§7.28 Sun raster).
    /// (§7.21 `k` Kerberos and §7.29 `z` Palladium are reserved, not data-file print commands.)
    private static let printFormatCodes: Set<Character> = [
        "f", "l", "o", "c", "d", "g", "n", "p", "r", "t", "v",
    ]

    /// Parse raw RFC 1179 §7 control file bytes into structured job metadata and directives.
    ///
    /// Decodes UTF-8 with MacRoman fallback (for Classic Mac OS 8.1–9 job/user names containing
    /// accented characters) and accepts LF, CR, or CRLF line endings.
    public static func parse(_ data: Data) -> LPRControlFile {
        let text = decodeLPRText(data)
        var cf = LPRControlFile()

        for line in splitControlFileLines(text) {
            // Byte/character 0 of every RFC 1179 §7 line is the single-character command code;
            // the remainder of the line is the operand with no intervening delimiter.
            guard let code = line.first else { continue }
            cf.rawLines.append(line)
            let value = String(line.dropFirst())

            switch code {
            case "H": // RFC 1179 §7.2: Host name
                if !value.isEmpty { cf.host = value }
            case "P": // RFC 1179 §7.8: User identification
                if !value.isEmpty { cf.user = value }
            case "J": // RFC 1179 §7.4: Job name for banner page
                if !value.isEmpty { cf.jobName = value }
            case "N": // RFC 1179 §7.7: Name of source file
                if !value.isEmpty { cf.sourceFileName = value }
            case "C": // RFC 1179 §7.1: Class for banner page
                if !value.isEmpty { cf.className = value }
            case "L": // RFC 1179 §7.5: Print banner page (user name)
                if !value.isEmpty { cf.bannerUser = value }
            case "T": // RFC 1179 §7.10: Title for pr
                if !value.isEmpty { cf.prTitle = value }
            case "U": // RFC 1179 §7.11: Unlink data file
                if !value.isEmpty { cf.unlinks.append(value) }
            default:
                // RFC 1179 §7.17–§7.28: Data file print directives (operand is the dfA... filename).
                if printFormatCodes.contains(code), !value.isEmpty {
                    cf.printDirectives.append(LPRPrintDirective(format: code, fileName: value))
                }
            }
        }

        return cf
    }
}

// MARK: - Received Job Models

/// Raw print job emitted by ``LPRSessionStateMachine`` when an RFC 1179 §5.2 receive-job
/// transaction completes at TCP EOF.
///
/// Associates one received data file (§6.3) with the session's target queue (§5.2) and
/// parsed control file (§6.2 / §7), if the client sent one.
public struct LPRCompletedRawJob: Equatable, Sendable {
    /// Target print queue name from the RFC 1179 §5.2 `0x02 <queue>\n` command.
    public let queue: String
    /// Data file name from the RFC 1179 §6.3 `0x03 <count> <name>\n` subcommand.
    public let dataFileName: String
    /// Complete raw print payload bytes (typically PostScript or plain text).
    public let data: Data
    /// Parsed RFC 1179 §7 control file for this job, or `nil` if the client omitted §6.2.
    public let controlFile: LPRControlFile?

    /// Create a completed raw job record ready for upper-layer metadata enrichment.
    public init(queue: String, dataFileName: String, data: Data, controlFile: LPRControlFile?) {
        self.queue = queue
        self.dataFileName = dataFileName
        self.data = data
        self.controlFile = controlFile
    }
}

/// Enriched LPR print job delivered by ``LPRServer`` to host print backends and UI logs.
///
/// Combines RFC 1179 §7 control file metadata (`H`, `P`, `J`, `N`) with PostScript DSC 2.0
/// header/trailer metadata (*Inside AppleTalk, 2nd Ed.*, Ch. 14 pp. 14-18–14-33) and TCP peer info.
public struct LPRReceivedJob: Equatable, Sendable {
    /// Unique identifier for tracking this job in UI lists and logs.
    public let id: UUID
    /// Raw queue name from RFC 1179 §5.2 (may be empty if client sent bare `0x02\n`).
    public let queue: String
    /// Data file name from RFC 1179 §6.3 (e.g. `"dfA001mac9"`).
    public let dataFileName: String
    /// Complete received print job payload bytes.
    public let data: Data
    /// Parsed RFC 1179 §7 control file, if supplied by the client.
    public let controlFile: LPRControlFile?
    /// PostScript DSC 2.0 metadata parsed from `data` (*Inside AppleTalk, 2nd Ed.*, Ch. 14).
    public let metadata: PostScriptMetadata
    /// Remote TCP peer IP address string used as host fallback when control file `H` is absent.
    public let peerAddress: String
    /// Host timestamp when the job completed reception.
    public let receivedAt: Date

    /// Create an enriched LPR job, automatically parsing PostScript DSC metadata when `metadata` is `nil`.
    public init(
        id: UUID = UUID(),
        queue: String,
        dataFileName: String,
        data: Data,
        controlFile: LPRControlFile? = nil,
        metadata: PostScriptMetadata? = nil,
        peerAddress: String = "",
        receivedAt: Date = Date()
    ) {
        self.id = id
        self.queue = queue
        self.dataFileName = dataFileName
        self.data = data
        self.controlFile = controlFile
        self.metadata = metadata ?? PostScriptMetadata.parse(data)
        self.peerAddress = peerAddress
        self.receivedAt = receivedAt
    }

    /// Best human-readable job title using fallback order:
    /// RFC 1179 §7.4 (`J`) -> PostScript `%%Title:` (Ch. 14 p. 14-27) -> RFC 1179 §7.7 (`N`) -> `"Untitled"`.
    public var title: String {
        if let j = nonEmptyTrimmed(controlFile?.jobName) { return j }
        if let psTitle = nonEmptyTrimmed(metadata.title) { return psTitle }
        if let n = nonEmptyTrimmed(controlFile?.sourceFileName) { return n }
        return "Untitled"
    }

    /// Best originating user name: RFC 1179 §7.8 (`P`) -> PostScript `%%For:` (Ch. 14 p. 14-26).
    public var user: String? {
        nonEmptyTrimmed(controlFile?.user) ?? nonEmptyTrimmed(metadata.forUser)
    }

    /// Best originating host name: RFC 1179 §7.2 (`H`) -> TCP remote peer IP address.
    public var host: String? {
        nonEmptyTrimmed(controlFile?.host) ?? nonEmptyTrimmed(peerAddress)
    }

    /// Effective queue name, defaulting to `"lp"` when the client sent an empty queue name in §5.2.
    public var effectiveQueue: String {
        let q = trimLPRWhitespaceAndNewlines(queue)
        return q.isEmpty ? "lp" : q
    }

    /// Compact `user@host` (or single component / `"LPR"`) summary suitable for logs and UI rows.
    public var userHostDisplay: String {
        switch (user, host) {
        case (let u?, let h?):
            return "\(u)@\(h)"
        case (let u?, nil):
            return u
        case (nil, let h?):
            return h
        case (nil, nil):
            return "LPR"
        }
    }
}

// MARK: - Deterministic Session State Machine

/// Side-effect actions produced by ``LPRSessionStateMachine`` for the transport layer to execute.
public enum LPRSessionAction: Equatable, Sendable {
    /// Transmit a single `0x00` positive acknowledgment octet (RFC 1179 §5–§6).
    case sendAck
    /// Transmit a single `0x01` negative acknowledgment octet (RFC 1179 §5–§6).
    case sendNak
    /// Format and transmit an RFC 1179 §5.3 (short) or §5.4 (long) human-readable queue status reply.
    case sendQueueStatus(queue: String, long: Bool, list: [String])
    /// Deliver a completed raw print job assembled from received §6.2 control and §6.3 data files.
    case emitJob(LPRCompletedRawJob)
    /// Close the TCP connection cleanly after flushing any prior outbound writes.
    case closeConnection
}

/// Pure, deterministic RFC 1179 per-connection protocol state machine (Sans-I/O).
///
/// State transitions per RFC 1179 §5–§6:
/// ```
/// awaitingCommand
///   |-- 0x01 (printWaitingJobs) / 0x05 (removeJobs) -----> ACK -> closed
///   |-- 0x03 / 0x04 (queue status short/long) -----------> status text -> closed
///   +-- 0x02 (receiveJob) -> ACK ------------------------> awaitingSubcommand
///         |-- 0x01 (abortJob) -> clear buffers, ACK -----> awaitingSubcommand
///         |-- 0x02 <N> <cf> -> ACK ----------------------> receivingControlFile(N + 0x00) -> ACK -> awaitingSubcommand
///         |-- 0x03 <N> <df> (N > 0) -> ACK --------------> receivingDataFileFixed(N + 0x00) -> ACK -> awaitingSubcommand
///         |-- 0x03 0 <df> (Apple LW 8.5.1+ quirk) -> ACK -> receivingDataFileUntilEOF -> EOF -> ACK, emitJob, closed
///         +-- TCP EOF -----------------------------------> emitJob(s), closed
/// ```
///
/// Handles arbitrary TCP segmentation (including 1-byte reads), both control-before-data and
/// data-before-control subcommand ordering (both permitted by RFC 1179 §6), and Apple LaserWriter
/// 8.5.1+ `0`-length stream-until-EOF data files.
public struct LPRSessionStateMachine: Sendable {
    private enum Phase {
        case awaitingCommand
        case awaitingSubcommand(queue: String)
        case receivingControlFile(queue: String, fileName: String, expectedBytes: Int, received: Data)
        case receivingDataFileFixed(queue: String, fileName: String, expectedBytes: Int, received: Data)
        case receivingDataFileUntilEOF(queue: String, fileName: String, received: Data)
        case closed
    }

    private struct ReceivedDataFile {
        let name: String
        let data: Data
    }

    /// Maximum allowed RFC 1179 §6.2 control file byte count before rejecting with NAK.
    public let maxControlFileBytes: Int
    /// Maximum RFC 1179 §6.3 data bytes accepted on one connection, over all of its data files,
    /// before rejecting with NAK.
    public let maxDataFileBytes: Int
    /// Maximum number of data files accepted on one connection.
    static let maxDataFileCount = 256
    /// Most print directives accepted in one control file. Each one prints a job, and several may name the same
    /// data file, which is how a client asks for copies.
    static let maxPrintDirectiveCount = 1_000
    /// Maximum allowed LF-terminated RFC 1179 §5/§6 command line length before rejecting with NAK.
    public let maxCommandLineBytes: Int
    /// Maximum wire-byte shortfall tolerated for Classic Mac OS fixed-length §6.2/§6.3 transfers
    /// that transmit their trailing `0x00` terminator 1–`maxShortfallBytes` bytes early
    /// (Mac OS 8.1 `PCFSharedLib68K.pef` `myTCPWriteSyncCompletionRoutine` `0x788c` quirk).
    public let maxShortfallBytes: Int

    private var phase: Phase = .awaitingCommand
    private var buffer = Data()

    /// The client has begun to send a job (RFC 1179 section 5.2, "Receive a printer job").
    var hasBegunJob: Bool {
        switch phase {
        case .awaitingCommand, .closed: false
        default: true
        }
    }
    private var activeQueue: String = ""
    private var controlFiles: [LPRControlFile] = []
    private var dataFiles: [ReceivedDataFile] = []
    /// Bytes held in `dataFiles`.
    private var completedDataBytes: Int { dataFiles.reduce(0) { $0 + $1.data.count } }
    private var finishedEOF = false

    /// Create a fresh RFC 1179 session state machine with configurable resource limits.
    public init(
        maxControlFileBytes: Int = LPRConstants.defaultMaxControlFileBytes,
        maxDataFileBytes: Int = LPRConstants.defaultMaxDataFileBytes,
        maxCommandLineBytes: Int = LPRConstants.defaultMaxCommandLineBytes,
        maxShortfallBytes: Int = LPRConstants.defaultMaxShortfallBytes
    ) {
        self.maxControlFileBytes = maxControlFileBytes
        self.maxDataFileBytes = maxDataFileBytes
        self.maxCommandLineBytes = maxCommandLineBytes
        self.maxShortfallBytes = max(0, maxShortfallBytes)
    }

    /// True once the session has transitioned to its terminal closed state.
    public var isClosed: Bool {
        if case .closed = phase { return true }
        return false
    }

    /// True when the state machine is in a fixed-length RFC 1179 §6.2/§6.3 receive phase and has
    /// already received a candidate `0x00` end-of-file terminator within `1...maxShortfallBytes`
    /// wire bytes of `expectedBytes + 1`, with a verified PostScript EOF or control-file boundary
    /// immediately preceding the `0x00`.
    ///
    /// Transport layers (such as ``LPRServer``) use this predicate to arm a bounded idle grace timer
    /// (`LPRConstants.defaultShortfallIdleTimeoutSeconds`) and invoke ``finishShortfallOnIdle()`` if
    /// no further bytes arrive. This breaks the live `ESTABLISHED` TCP deadlock observed with
    /// Mac OS 8.1 LaserWriter 8.5.1 (`PCFSharedLib68K.pef` `send_LPRHandshake` `0x4afa`) without
    /// ever triggering on arbitrary binary payloads.
    public var isAwaitingShortfallIdleConfirmation: Bool {
        guard !isClosed, maxShortfallBytes > 0, buffer.isEmpty else { return false }
        switch phase {
        case .receivingDataFileFixed(_, _, let expectedBytes, let received):
            let missingWireBytes = (expectedBytes + 1) - received.count
            guard missingWireBytes >= 1 && missingWireBytes <= maxShortfallBytes else { return false }
            guard received.count >= 2, received.last == LPRConstants.ackByte else { return false }
            return Self.looksLikeCompletedPostScriptData(received.dropLast())

        case .receivingControlFile(_, _, let expectedBytes, let received):
            let missingWireBytes = (expectedBytes + 1) - received.count
            guard missingWireBytes >= 1 && missingWireBytes <= maxShortfallBytes else { return false }
            guard received.count >= 2, received.last == LPRConstants.ackByte else { return false }
            return Self.looksLikeCompletedControlFileData(received.dropLast())

        case .awaitingCommand, .awaitingSubcommand, .receivingDataFileUntilEOF, .closed:
            return false
        }
    }

    /// Feed incoming TCP bytes and return the ordered list of protocol actions to perform.
    ///
    /// Processes as many complete commands, subcommands, and file payloads as are available in
    /// the accumulated stream buffer, preserving partial frames across calls.
    public mutating func feed(_ chunk: Data) -> [LPRSessionAction] {
        guard !chunk.isEmpty, !isClosed else { return [] }
        buffer.append(chunk)

        var actions: [LPRSessionAction] = []

        loop: while !isClosed {
            switch phase {
            case .awaitingCommand:
                // RFC 1179 §5 commands are delimited by ASCII LF (0x0A).
                guard let line = extractLine() else {
                    if buffer.count > maxCommandLineBytes {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                    }
                    break loop
                }
                guard let command = LPRDaemonCommand.parse(line) else {
                    phase = .closed
                    actions.append(.sendNak)
                    actions.append(.closeConnection)
                    break loop
                }
                switch command {
                case .printWaitingJobs:
                    // RFC 1179 §5.1: jobs are processed immediately on receipt, so acknowledge and close.
                    phase = .closed
                    actions.append(.sendAck)
                    actions.append(.closeConnection)
                    break loop

                case .receiveJob(let queue):
                    // RFC 1179 §5.2: acknowledge with 0x00 and enter the §6 subcommand loop.
                    activeQueue = queue
                    phase = .awaitingSubcommand(queue: queue)
                    actions.append(.sendAck)

                case .sendQueueStateShort(let queue, let list):
                    // RFC 1179 §5.3: reply with short status text (no leading 0x00 ACK) then close.
                    phase = .closed
                    actions.append(.sendQueueStatus(queue: queue, long: false, list: list))
                    actions.append(.closeConnection)
                    break loop

                case .sendQueueStateLong(let queue, let list):
                    // RFC 1179 §5.4: reply with long status text (no leading 0x00 ACK) then close.
                    phase = .closed
                    actions.append(.sendQueueStatus(queue: queue, long: true, list: list))
                    actions.append(.closeConnection)
                    break loop

                case .removeJobs:
                    // RFC 1179 §5.5: virtual printer holds no queued backlog, so acknowledge and close.
                    phase = .closed
                    actions.append(.sendAck)
                    actions.append(.closeConnection)
                    break loop
                }

            case .awaitingSubcommand(let queue):
                // RFC 1179 §6 subcommands are delimited by ASCII LF (0x0A).
                guard let line = extractLine() else {
                    if buffer.count > maxCommandLineBytes {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                    }
                    break loop
                }
                guard let sub = LPRReceiveSubcommand.parse(line) else {
                    phase = .closed
                    actions.append(.sendNak)
                    actions.append(.closeConnection)
                    break loop
                }
                switch sub {
                case .abortJob:
                    // RFC 1179 §6.1: discard all control and data files received for this job, then ACK.
                    controlFiles.removeAll()
                    dataFiles.removeAll()
                    actions.append(.sendAck)

                case .receiveControlFile(let count, let name):
                    // RFC 1179 §6.2: reject oversized control files with NAK; otherwise ACK and read body.
                    guard count <= maxControlFileBytes else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    var storage = Data()
                    storage.reserveCapacity(min(count, 65_536))
                    phase = .receivingControlFile(queue: queue, fileName: name, expectedBytes: count, received: storage)
                    actions.append(.sendAck)

                case .receiveDataFile(let count, let name):
                    // RFC 1179 §6.3: reject oversized data files with NAK; otherwise ACK and read body.
                    // Earlier files stay in memory until TCP EOF, so they count as well.
                    guard count <= maxDataFileBytes - completedDataBytes,
                          dataFiles.count < Self.maxDataFileCount else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    if count == 0 {
                        // Apple LaserWriter 8.5.1+ / Mac OS 8.1–9 LPR streaming quirk:
                        // count == 0 means the client does not know the final PostScript size ahead
                        // of time and will stream bytes until TCP write half-close (EOF).
                        phase = .receivingDataFileUntilEOF(queue: queue, fileName: name, received: Data())
                    } else {
                        var storage = Data()
                        storage.reserveCapacity(min(count, 65_536))
                        phase = .receivingDataFileFixed(queue: queue, fileName: name, expectedBytes: count, received: storage)
                    }
                    actions.append(.sendAck)
                }

            case .receivingControlFile(let queue, let fileName, let expectedBytes, var received):
                // RFC 1179 §6.2: read exactly `expectedBytes` octets of control file content.
                // Drop the reference held by `phase`, so appending does not copy the whole file.
                phase = .awaitingSubcommand(queue: queue)
                if received.count < expectedBytes {
                    let needed = expectedBytes - received.count
                    let available = min(needed, buffer.count)
                    if available == 0 {
                        phase = .receivingControlFile(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    received.append(buffer.prefix(available))
                    buffer.discardFirst(available)
                }
                if received.count == expectedBytes {
                    // RFC 1179 §6.2: client MUST follow the file body with a single 0x00 octet.
                    guard let terminator = buffer.first else {
                        phase = .receivingControlFile(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    buffer.discardFirst(1)
                    guard terminator == LPRConstants.ackByte else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    guard addControlFile(received) else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    phase = .awaitingSubcommand(queue: queue)
                    actions.append(.sendAck)
                } else {
                    phase = .receivingControlFile(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                    break loop
                }

            case .receivingDataFileFixed(let queue, let fileName, let expectedBytes, var received):
                // RFC 1179 §6.3: read exactly `expectedBytes` octets of print data.
                // Drop the reference held by `phase`, so appending does not copy the whole file.
                phase = .awaitingSubcommand(queue: queue)
                if received.count < expectedBytes {
                    let needed = expectedBytes - received.count
                    let available = min(needed, buffer.count)
                    if available == 0 {
                        phase = .receivingDataFileFixed(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    received.append(buffer.prefix(available))
                    buffer.discardFirst(available)
                }
                if received.count == expectedBytes {
                    // RFC 1179 §6.3: client MUST follow the data body with a single 0x00 octet.
                    guard let terminator = buffer.first else {
                        phase = .receivingDataFileFixed(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                        break loop
                    }
                    buffer.discardFirst(1)
                    guard terminator == LPRConstants.ackByte else {
                        phase = .closed
                        actions.append(.sendNak)
                        actions.append(.closeConnection)
                        break loop
                    }
                    dataFiles.append(ReceivedDataFile(name: fileName, data: received))
                    phase = .awaitingSubcommand(queue: queue)
                    actions.append(.sendAck)
                } else {
                    phase = .receivingDataFileFixed(queue: queue, fileName: fileName, expectedBytes: expectedBytes, received: received)
                    break loop
                }

            case .receivingDataFileUntilEOF(let queue, let fileName, var received):
                // Apple LaserWriter 8.5.1+ 0-length streaming mode: accumulate all bytes until EOF,
                // enforcing `maxDataFileBytes` to prevent unbounded memory growth.
                guard !buffer.isEmpty else {
                    phase = .receivingDataFileUntilEOF(queue: queue, fileName: fileName, received: received)
                    break loop
                }
                if completedDataBytes + received.count + buffer.count > maxDataFileBytes {
                    buffer.removeAll()
                    phase = .closed
                    actions.append(.sendNak)
                    actions.append(.closeConnection)
                    break loop
                }
                // Drop the reference held by `phase`, so appending does not copy the whole file.
                phase = .awaitingSubcommand(queue: queue)
                received.append(buffer)
                buffer.removeAll(keepingCapacity: true)
                phase = .receivingDataFileUntilEOF(queue: queue, fileName: fileName, received: received)
                break loop

            case .closed:
                break loop
            }
        }

        return actions
    }

    /// Complete a fixed-length RFC 1179 §6.2/§6.3 transfer that went idle within the Classic Mac
    /// shortfall window after sending its trailing `0x00` terminator.
    ///
    /// Called by ``LPRServer`` only when ``isAwaitingShortfallIdleConfirmation`` remained true for
    /// the entire idle grace window (meaning the peer stopped transmitting and is blocked waiting
    /// for our RFC 1179 §6 `0x00` ACK, as in Mac OS 8.1 `PCFSharedLib68K.pef` `send_LPRHandshake`
    /// `0x4afa`). Strips the absorbed trailing `0x00` terminator, commits the received file,
    /// transitions back to `.awaitingSubcommand` so a data-first client can proceed to transmit its
    /// §6.2 control file, and emits `[.sendAck]`.
    public mutating func finishShortfallOnIdle() -> [LPRSessionAction] {
        guard isAwaitingShortfallIdleConfirmation else { return [] }

        switch phase {
        case .receivingDataFileFixed(let queue, let fileName, _, let received):
            // Strip the RFC 1179 §6.3 trailing 0x00 terminator that was absorbed into `received`
            // because the client's transmitted payload was 1..maxShortfallBytes short of `expectedBytes`.
            let payload = Data(received.dropLast())
            dataFiles.append(ReceivedDataFile(name: fileName, data: payload))
            phase = .awaitingSubcommand(queue: queue)
            return [.sendAck]

        case .receivingControlFile(let queue, _, _, let received):
            // Strip the RFC 1179 §6.2 trailing 0x00 terminator absorbed into the control file buffer
            // (RFC 1179 §7 control files are strictly text and never contain NUL bytes).
            let payload = Data(received.dropLast())
            guard addControlFile(payload) else {
                phase = .closed
                return [.sendNak, .closeConnection]
            }
            phase = .awaitingSubcommand(queue: queue)
            return [.sendAck]

        case .awaitingCommand, .awaitingSubcommand, .receivingDataFileUntilEOF, .closed:
            return []
        }
    }

    /// Signal TCP EOF (remote write half-close or disconnect) and emit any completed jobs.
    ///
    /// Idempotent: calling `finishEOF()` more than once (for example on both `.inputClosed` and
    /// `channelInactive`) returns an empty array after the first invocation.
    ///
    /// - In `.receivingDataFileUntilEOF` (`0`-length streaming mode), commits the accumulated stream
    ///   and emits `.sendAck` (`0x00`) before closing so clients that half-closed write receive
    ///   confirmation of job acceptance.
    /// - In fixed-length phases:
    ///   - Exact `expectedBytes` without a trailing `0x00` is salvaged verbatim (binary-safe), unless
    ///     the final byte is `0x00` immediately following a PostScript EOF trailer (1-byte shortfall),
    ///     in which case the absorbed `0x00` is stripped and `.sendAck` is sent.
    ///   - A small Classic Mac shortfall (`1...maxShortfallBytes` wire bytes short of `expectedBytes + 1`)
    ///     at TCP EOF is salvaged (stripping any absorbed trailing `0x00` terminator) and acknowledged
    ///     with `.sendAck` so half-closed clients also receive confirmation.
    ///
    /// - Parameter isCutOff: The connection ended without the client closing its side. In `0`-length streaming mode
    ///   nothing else marks the end of the data, so an unfinished document is dropped instead of printed as whole.
    public mutating func finishEOF(isCutOff: Bool = false) -> [LPRSessionAction] {
        guard !finishedEOF else { return [] }
        finishedEOF = true

        var actions: [LPRSessionAction] = []

        switch phase {
        case .receivingDataFileUntilEOF where isCutOff:
            break

        case .receivingDataFileUntilEOF(_, let fileName, let received):
            // Commit the EOF-delimited data stream and send the final 0x00 ACK over the still-open
            // server-to-client half of the TCP connection.
            dataFiles.append(ReceivedDataFile(name: fileName, data: received))
            actions.append(.sendAck)

        case .receivingDataFileFixed(_, let fileName, let expectedBytes, let received):
            let missingWireBytes = (expectedBytes + 1) - received.count
            if received.count == expectedBytes {
                if maxShortfallBytes > 0,
                   received.count >= 2,
                   received.last == LPRConstants.ackByte,
                   Self.looksLikeCompletedPostScriptData(received.dropLast()) {
                    // 1-byte shortfall where the RFC 1179 §6.3 0x00 terminator landed at byte `expectedBytes`.
                    dataFiles.append(ReceivedDataFile(name: fileName, data: Data(received.dropLast())))
                    actions.append(.sendAck)
                } else {
                    // Tolerate non-compliant clients that close immediately after sending exact byte count.
                    dataFiles.append(ReceivedDataFile(name: fileName, data: received))
                }
            } else if maxShortfallBytes > 0,
                      received.count > 0,
                      missingWireBytes >= 1 && missingWireBytes <= maxShortfallBytes {
                if received.count >= 2 && received.last == LPRConstants.ackByte {
                    // Peer closed after transmitting a Classic Mac shortfall payload + 0x00 terminator
                    // (e.g. Mac OS 8.1 LW 8.5.1 `314071` data + `0x00` vs declared `314073`).
                    dataFiles.append(ReceivedDataFile(name: fileName, data: Data(received.dropLast())))
                    actions.append(.sendAck)
                } else if Self.looksLikeCompletedPostScriptData(received) {
                    // Peer closed immediately after PostScript EOF trailer within the shortfall window.
                    dataFiles.append(ReceivedDataFile(name: fileName, data: received))
                    actions.append(.sendAck)
                }
            }

        case .receivingControlFile(_, _, let expectedBytes, let received):
            let missingWireBytes = (expectedBytes + 1) - received.count
            if received.count == expectedBytes {
                // RFC 1179 §7 control files are text and never end with NUL; strip an absorbed 0x00 if present.
                let hasAbsorbedTerminator = maxShortfallBytes > 0 && received.count >= 2 && received.last == LPRConstants.ackByte
                let cleaned = hasAbsorbedTerminator ? Data(received.dropLast()) : received
                _ = addControlFile(cleaned)
                if hasAbsorbedTerminator {
                    actions.append(.sendAck)
                }
            } else if maxShortfallBytes > 0,
                      received.count > 0,
                      missingWireBytes >= 1 && missingWireBytes <= maxShortfallBytes {
                let hasAbsorbedTerminator = received.count >= 2 && received.last == LPRConstants.ackByte
                let cleaned = hasAbsorbedTerminator ? Data(received.dropLast()) : received
                if Self.looksLikeCompletedControlFileData(cleaned) {
                    _ = addControlFile(cleaned)
                    if hasAbsorbedTerminator {
                        actions.append(.sendAck)
                    }
                }
            }

        case .awaitingCommand, .awaitingSubcommand, .closed:
            break
        }

        if !dataFiles.isEmpty {
            let jobs = assembleCompletedJobs()
            for job in jobs {
                actions.append(.emitJob(job))
            }
        }

        if !isClosed {
            phase = .closed
            actions.append(.closeConnection)
        }
        return actions
    }

    /// Format an RFC 1179 §5.3 (short) or §5.4 (long) plain-text queue status response.
    ///
    /// RFC 1179 §5.3–§5.4 specifies an ASCII status report followed by connection close (no
    /// leading `0x00` ACK byte). Standard BSD `lpq` and Mac OS Desktop Printer Utility look for
    /// `"is ready"` / `"no entries"` lines.
    public static func formatQueueStatus(
        printerName: String,
        queue: String,
        long: Bool,
        activeJobCount: Int = 0
    ) -> String {
        let displayPrinter = trimLPRWhitespaceAndNewlines(printerName)
        let effectivePrinter = displayPrinter.isEmpty ? "AfterTalk LaserWriter" : displayPrinter
        let trimmedQueue = trimLPRWhitespaceAndNewlines(queue)
        let effectiveQueue = trimmedQueue.isEmpty ? "lp" : trimmedQueue

        if long {
            if activeJobCount > 0 {
                return "\(effectivePrinter) (\(effectiveQueue)) is ready and printing\n\(activeJobCount) active job(s)\n"
            }
            return "\(effectivePrinter) (\(effectiveQueue)) is ready\nno entries\n"
        } else {
            if activeJobCount > 0 {
                return "\(effectivePrinter) is ready and printing\n\(activeJobCount) active job(s)\n"
            }
            return "\(effectivePrinter) is ready\nno entries\n"
        }
    }

    // MARK: - Helpers

    /// O(1) check whether a candidate data payload (with any absorbed `0x00` terminator stripped)
    /// ends with a recognized PostScript DSC/EOT trailer.
    ///
    /// Inspects only a bounded 64-byte tail window (plus the 2-byte `%!` header when checking
    /// truncated `%%E` or `0x04` EOT) so arbitrary binary files that pause on an interior `0x00`
    /// byte never trigger shortfall completion.
    ///
    /// Recognized trailers:
    /// - `%%EOF` (Adobe PostScript DSC 2.0/3.0 trailer, *Inside AppleTalk, 2nd Ed.*, Ch. 14)
    /// - `%%EO` (exact 1-byte truncated `%%EOF\r` observed live from Mac OS 8.1 LaserWriter 8.5.1
    ///   `PCFSharedLib68K.pef` in PR #142)
    /// - `%%E` (2-byte truncated `%%EOF`, accepted only when payload starts with `%!PS`)
    /// - `0x04` (ASCII Ctrl-D / PostScript EOT, accepted when payload starts with `%!`)
    private static func looksLikeCompletedPostScriptData(_ payload: Data.SubSequence) -> Bool {
        guard !payload.isEmpty else { return false }

        // Examine only the final 64 bytes to stay O(1) on multi-megabyte print jobs.
        let tailWindow = payload.suffix(64)
        var trimmed = tailWindow[...]
        while let last = trimmed.last, last == 0x0D || last == 0x0A || last == 0x20 || last == 0x09 {
            trimmed = trimmed.dropLast()
        }
        guard !trimmed.isEmpty else { return false }

        let startsWithPSMagic = payload.count >= 2
            && payload[payload.startIndex] == 0x25 // '%'
            && payload[payload.index(after: payload.startIndex)] == 0x21 // '!'

        // Apple LaserWriter drivers frequently append ASCII EOT (0x04) after `%%EOF\r`.
        if trimmed.last == 0x04 {
            if startsWithPSMagic {
                return true
            }
            trimmed = trimmed.dropLast()
            while let last = trimmed.last, last == 0x0D || last == 0x0A || last == 0x20 || last == 0x09 {
                trimmed = trimmed.dropLast()
            }
        }

        // Exact ASCII byte suffixes (zero regexes, WASI-safe): `%%EOF` and `%%EO`.
        let eofMarker: [UInt8] = [0x25, 0x25, 0x45, 0x4F, 0x46] // "%%EOF"
        let eoMarker: [UInt8] = [0x25, 0x25, 0x45, 0x4F]        // "%%EO"
        let eMarker: [UInt8] = [0x25, 0x25, 0x45]               // "%%E"

        if trimmed.count >= eofMarker.count && trimmed.suffix(eofMarker.count).elementsEqual(eofMarker) {
            return true
        }
        if trimmed.count >= eoMarker.count && trimmed.suffix(eoMarker.count).elementsEqual(eoMarker) {
            return true
        }
        if startsWithPSMagic && trimmed.count >= eMarker.count && trimmed.suffix(eMarker.count).elementsEqual(eMarker) {
            return true
        }
        return false
    }

    /// Check whether a candidate RFC 1179 §7 control file payload (with any absorbed trailing `0x00`
    /// stripped) is valid text containing at least one recognized §7 directive and no interior NULs.
    private static func looksLikeCompletedControlFileData(_ payload: Data.SubSequence) -> Bool {
        guard !payload.isEmpty else { return false }
        // RFC 1179 §7 control files are plain ASCII/MacRoman text and never contain interior NUL bytes.
        guard !payload.contains(0x00) else { return false }
        // Require at least one line break (LF 0x0A or CR 0x0D) and at least one recognized §7 field.
        guard payload.contains(0x0A) || payload.contains(0x0D) else { return false }
        let parsed = LPRControlFile.parse(Data(payload))
        return parsed.host != nil
            || parsed.user != nil
            || parsed.jobName != nil
            || parsed.sourceFileName != nil
            || !parsed.printDirectives.isEmpty
            || !parsed.unlinks.isEmpty
    }

    /// Extract and remove the next LF-terminated (`0x0A`) line from `buffer`, excluding the LF.
    private mutating func extractLine() -> Data? {
        guard let nlIndex = buffer.firstIndex(of: 0x0A) else { return nil }
        let line = Data(buffer[buffer.startIndex..<nlIndex])
        // Use distance(from:to:) so slices with non-zero startIndex remove the exact byte count.
        let removeCount = buffer.distance(from: buffer.startIndex, to: nlIndex) + 1
        buffer.discardFirst(removeCount)
        return line
    }

    /// Keeps a control file (RFC 1179 §6.2). A client may send several jobs over one connection, each with its own.
    /// Returns false if the connection has sent more of them, or more print directives, than any real client does.
    private mutating func addControlFile(_ data: Data) -> Bool {
        let parsed = LPRControlFile.parse(data)
        let directiveCount = controlFiles.reduce(parsed.printDirectives.count) { $0 + $1.printDirectives.count }
        guard controlFiles.count < Self.maxDataFileCount, directiveCount <= Self.maxPrintDirectiveCount else {
            return false
        }
        controlFiles.append(parsed)
        return true
    }

    /// Match received RFC 1179 §6.3 data files against §7 print directives in control-file order,
    /// followed by any unreferenced data files so jobs without a control file still print.
    private func assembleCompletedJobs() -> [LPRCompletedRawJob] {
        var emitted: [LPRCompletedRawJob] = []
        var consumedIndices = Set<Int>()

        // First emit data files in the exact order requested by RFC 1179 §7.17–§7.28 directives.
        for cf in controlFiles {
            // A directive that names the same file again asks for another copy. A later job may reuse the name for
            // its own file.
            let usedByEarlierJobs = consumedIndices
            for directive in cf.printDirectives {
                if let idx = dataFiles.indices.first(where: {
                    dataFiles[$0].name == directive.fileName && !usedByEarlierJobs.contains($0)
                }) {
                    let df = dataFiles[idx]
                    emitted.append(LPRCompletedRawJob(
                        queue: activeQueue,
                        dataFileName: df.name,
                        data: df.data,
                        controlFile: cf
                    ))
                    consumedIndices.insert(idx)
                }
            }
        }

        // Emit any remaining received data files (e.g. if control file was omitted or used different names).
        for (idx, df) in dataFiles.enumerated() where !consumedIndices.contains(idx) {
            emitted.append(LPRCompletedRawJob(
                queue: activeQueue,
                dataFileName: df.name,
                data: df.data,
                controlFile: controlFiles.last
            ))
        }

        return emitted
    }
}

// MARK: - Private Text Helpers

/// Decode LPR command/control-file bytes as UTF-8, falling back to Classic MacRoman
/// (*Inside AppleTalk, 2nd Ed.*, App. D) for Mac OS 8.1–9 clients sending 8-bit MacRoman names.
private func decodeLPRText(_ data: Data) -> String {
    if let utf8 = String(data: data, encoding: .utf8) {
        return utf8
    }
    return MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
}

/// Split an RFC 1179 §7 control file into non-empty lines, tolerating LF, CR, and CRLF endings.
private func splitControlFileLines(_ text: String) -> [String] {
    var lines: [String] = []
    var current = ""
    var previousWasCR = false
    for scalar in text.unicodeScalars {
        if scalar == "\r" {
            if !current.isEmpty {
                lines.append(current)
                current = ""
            }
            previousWasCR = true
        } else if scalar == "\n" {
            // Collapse CRLF into a single line break so we don't emit spurious breaks.
            if !previousWasCR && !current.isEmpty {
                lines.append(current)
                current = ""
            }
            previousWasCR = false
        } else {
            previousWasCR = false
            current.unicodeScalars.append(scalar)
        }
    }
    if !current.isEmpty {
        lines.append(current)
    }
    return lines
}

/// Split an RFC 1179 §5 operand tail on ASCII space (`0x20`) or horizontal tab (`0x09`).
private func splitWhitespaceTokens(_ text: String) -> [String] {
    text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
}

/// Trim leading/trailing ASCII space and tab characters (WASI-safe without `CharacterSet`).
private func trimLPRWhitespace(_ text: String) -> String {
    var slice = text[...]
    while let first = slice.first, first == " " || first == "\t" {
        slice = slice.dropFirst()
    }
    while let last = slice.last, last == " " || last == "\t" {
        slice = slice.dropLast()
    }
    return String(slice)
}

/// Trim leading/trailing whitespace and newline characters (WASI-safe without `CharacterSet`).
private func trimLPRWhitespaceAndNewlines(_ text: String) -> String {
    var slice = text[...]
    while let first = slice.first, first.isWhitespace || first.isNewline {
        slice = slice.dropFirst()
    }
    while let last = slice.last, last.isWhitespace || last.isNewline {
        slice = slice.dropLast()
    }
    return String(slice)
}

/// Return a trimmed string if non-empty, or `nil` when absent or whitespace-only.
private func nonEmptyTrimmed(_ value: String?) -> String? {
    guard let raw = value else { return nil }
    let trimmed = trimLPRWhitespaceAndNewlines(raw)
    return trimmed.isEmpty ? nil : trimmed
}

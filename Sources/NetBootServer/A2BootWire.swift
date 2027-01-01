// A2BootWire.swift
// NetBootServer
//
// Pure-Swift, WASI-safe wire protocol codec and data models for Apple IIgs and
// Apple IIe diskless NetBoot (`a2boot`) over AppleTalk NBP + ATP (Stage 0–2 boot blocks).
//
// Authoritative Specifications & Verified References:
// - *Inside AppleTalk, Second Edition* (1990), Chapter 7: Name Binding Protocol (NBP, pp. 7-4–7-17;
//   entity names `object:type@zone` <= 32B each pp. 7-4–7-5, aliases & unique per-socket enumerators
//   pp. 7-6, 7-9, NIS socket 2 p. 7-7, `LkUp`/`LkUp-Reply`/`FwdReq` Figs. 7-1 & 7-2 pp. 7-14–7-17)
// - *Inside AppleTalk, Second Edition* (1990), Chapter 9: AppleTalk Transaction Protocol (ATP, pp. 9-3–9-28;
//   DDP protocol type 3 App. C p. C-10; ALO p. 9-5; XO RspCB caching & TRel pp. 9-6–9-8, 9-21–9-25;
//   max 578B ATP data per packet p. 9-9; 8-byte ATP header Fig. 9-7 p. 9-14; CI flags p. 9-15)
// - *Inside AppleTalk, Second Edition* (1990), Chapter 13: AppleTalk Filing Protocol (AFP 1.1/2.0,
//   Apple II ProDOS support pp. 13-6, 13-11; 6-byte ProDOS Info Fig. 13-4 pp. 13-18–13-20;
//   `FPGetSrvrParms` `HasConfigInfo` bit 0 `0x01` pp. 13-98–13-99)
// - Netatalk `contrib/a2boot/a2boot.c` & `contrib/a2boot/meson.build` + `libatalk/atp/`
//   (`ATP_HDRSIZE = 5` = 1B DDP type + 4B `atphdr`, so `buf[0..3]` IS ATP User Bytes 0..3):
//   - Default ATP socket `3` (`atp_open((uint8_t)3, ...)`); clients resolve socket via NBP tuple.
//   - NBP registrations in local zone (`*`):
//     1. `<server>:Apple //gs@<zone>`     -> `ProDOS16 Boot Blocks` (boot type `0x01`, IIgs Stage 0->1)
//     2. `<server>:Apple //e Boot@<zone>` -> `Apple //e Boot Blocks` (boot type `0x02`, IIe WS Card)
//     3. `<server>:ProDOS16 Image@<zone>` -> `ProDOS16 Image`       (boot type `0x03`, IIgs Stage 1->2 "Fizzy")
// - Apple //e Workstation Card / Apple IIgs client verification (`mgcaret/NetBoot_LC.s`, Michael Guidero):
//   - `FindSrv`: `NBPLookup` for `=:Apple //e Boot@*` -> copies 4-byte `net(2)+node(1)+sock(1)` from NBP tuple.
//   - `ATPparms`: `req buffer size = 0`, 4-byte User Bytes `[bootType, blockLo, blockHi, 0x00]`,
//     `ATPbmap = 0x01`, `BDS` length `0x0200` (512 bytes).
//   - `ATPBoot`: checks `Status` byte 0 (`userBytes[0]`): `0x00` = OK (increment `BlkNum`, advance `$0200`
//     bytes at `$0800`), `0x01` = EOF (disable interrupts and `JMP $0800` to execute downloaded stage).
//
// Exact ATP Wire Layout inside DDP Protocol Type `3` (*Inside AppleTalk* Ch. 9 Fig. 9-7 p. 9-14):
// ```
// Offset  Size  Field
// 0       1     ATP Control Information: [Func:2][XO:1][EOM:1][STS:1][TRelTimeout:3]
// 1       1     ATP Bitmap (TReq, typically 0x01) / Sequence Number 0..7 (TResp) / Unused (TRel)
// 2..3    2     ATP Transaction ID (TID, UInt16 BE)
// 4..7    4     ATP User Bytes:
//                 - TReq:
//                     byte 0: Boot file selector (0x01=ProDOS16 Boot Blocks, 0x02=Apple //e Boot, 0x03=ProDOS16 Image)
//                     byte 1: 16-bit block number LOW byte  (6502/65816 little-endian)
//                     byte 2: 16-bit block number HIGH byte (6502/65816 little-endian)
//                     byte 3: Reserved (0x00)
//                     File offset = UInt64(blockNumber) * 512 (0x200)
//                 - TResp:
//                     byte 0: Status (0x00 = TL_OK full 512B block, 0x01 = TL_EOF / error)
//                     bytes 1..3: 0x00, 0x00, 0x00
// 8..519  512   ATP Data payload (512-byte ProDOS block; zero-padded on EOF; Pascal error on bad request)
// ```

public import AppleTalkCore
public import Foundation

// MARK: - Protocol Constants

/// Wire constants for the Apple IIgs / Apple IIe `a2boot` AppleTalk boot protocol.
///
/// Verified against *Inside AppleTalk, Second Edition* Ch. 7 (NBP) & Ch. 9 (ATP),
/// Netatalk `contrib/a2boot/a2boot.c`, and Apple //e Workstation Card `NetBoot_LC.s`.
public enum A2BootConstants {
    /// NBP entity type registered for Apple IIgs Stage 0→1 boot blocks (`ProDOS16 Boot Blocks`).
    /// Looked up by Apple IIgs ROM 01 & ROM 03 (`=:Apple //gs@*`).
    public static let nbpTypeIIgs = "Apple //gs"

    /// NBP entity type registered for Apple IIe Workstation Card boot blocks (`Apple //e Boot Blocks`).
    /// Looked up by the Apple IIe Workstation Card & `NetBoot_LC.s` (`=:Apple //e Boot@*`).
    public static let nbpTypeIIe = "Apple //e Boot"

    /// NBP entity type registered for Apple IIgs Stage 1→2 boot image (`ProDOS16 Image` / "Fizzy").
    /// Looked up by Apple IIgs Stage 1 (`=:ProDOS16 Image@*`).
    public static let nbpTypeProDOS16Image = "ProDOS16 Image"

    /// Fixed ProDOS block size per `a2boot` ATP response packet (`512` bytes = `0x0200`).
    /// Fits within the 578-byte ATP per-packet data limit (*Inside AppleTalk* Ch. 9 p. 9-9).
    public static let blockSize: Int = 512

    /// Semi-official default DDP socket bound by Netatalk `a2boot.c` (`atp_open((uint8_t)3, ...)`).
    /// Real Apple IIgs and Apple IIe clients always use the socket returned in the NBP `LkUp-Reply` tuple.
    public static let defaultSocket: UInt8 = 3

    /// Response ATP user byte 0 (`TL_OK = 0x00`): full 512-byte block returned, keep requesting blocks.
    public static let statusOK: UInt8 = 0x00

    /// Response ATP user byte 0 (`TL_EOF = 0x01`): end of boot file reached (or error), stop requesting.
    public static let statusEOF: UInt8 = 0x01

    /// Default ASCII error payload placed as a Pascal string in `TResp` data for invalid boot types
    /// (matches Netatalk `contrib/a2boot/a2boot.c` line 59).
    public static let badRequestMessage = "Bad request!"

    /// Default AppleTalk AFP volume name for paired ProDOS / GS/OS startup files.
    ///
    /// ProDOS 8 only accepts names of up to 15 letters, digits and periods that begin with a letter
    /// (*ProDOS 8 Technical Reference Manual*, "Pathnames"). Apple's File Server Log On V1.5, part of
    /// `ProDOS16 Image`, refuses any other volume: "This volume does not have a proper ProDOS pathname
    /// and cannot be used". `A2BOOT` is also the volume that A2SERVER's `ATINIT` files name.
    public static let defaultAFPVolumeName = "A2BOOT"
}

// MARK: - Boot File Kinds (Stage 0–2)

/// Identifies which Apple II boot block file or OS image an `a2boot` ATP request targets
/// (carried in ATP `TReq` User Byte `0`; Netatalk `contrib/a2boot/a2boot.c` lines 231–249;
/// Apple //e Workstation Card `NetBoot_LC.s` `ATPparms`).
public enum A2BootFileKind: UInt8, Sendable, Equatable, Hashable, CaseIterable, Codable {
    /// `0x01`: Apple IIgs Stage 1 boot blocks (`ProDOS16 Boot Blocks`, ROM 01 & ROM 03).
    /// Advertised via NBP type `"Apple //gs"`.
    case proDOS16BootBlocks = 0x01

    /// `0x02`: Apple IIe Workstation Card boot blocks (`Apple //e Boot Blocks`).
    /// Advertised via NBP type `"Apple //e Boot"`.
    case appleIIeBootBlocks = 0x02

    /// `0x03`: Apple IIgs Stage 2 ("Fizzy") & ProDOS/GS/OS network boot image (`ProDOS16 Image`).
    /// Advertised via NBP type `"ProDOS16 Image"`.
    case proDOS16Image = 0x03

    /// Exact NBP entity type string registered for this boot file (*Inside AppleTalk* Ch. 7 p. 7-4;
    /// Netatalk `a2boot.c` lines 199–201).
    public var nbpType: String {
        switch self {
        case .proDOS16BootBlocks: return A2BootConstants.nbpTypeIIgs
        case .appleIIeBootBlocks: return A2BootConstants.nbpTypeIIe
        case .proDOS16Image:      return A2BootConstants.nbpTypeProDOS16Image
        }
    }

    /// Human-readable file title shown in CLI, MCP, and Platinum GUI tables.
    public var displayName: String {
        switch self {
        case .proDOS16BootBlocks: return "ProDOS16 Boot Blocks"
        case .appleIIeBootBlocks: return "Apple //e Boot Blocks"
        case .proDOS16Image:      return "ProDOS16 Image"
        }
    }

    /// Concise boot-stage description for Activity and Settings tables.
    public var stageLabel: String {
        switch self {
        case .proDOS16BootBlocks: return "Apple IIgs Stage 0/1"
        case .appleIIeBootBlocks: return "Apple IIe Stage 0/1"
        case .proDOS16Image:      return "Apple IIgs Stage 2"
        }
    }

    /// Ordered candidate filenames recognized when scanning a host `a2boot` folder.
    ///
    /// Includes both the clean AppleShare names and Netatalk's CAP/hex-escaped slash name
    /// (`"Apple :2f:2fe Boot Blocks"`, `contrib/a2boot/meson.build`) since `/` is illegal in
    /// POSIX filenames on macOS and Linux.
    public var candidateFileNames: [String] {
        switch self {
        case .proDOS16BootBlocks:
            return [
                "ProDOS16 Boot Blocks",
                "ProDOS16.Boot.Blocks",
                "prodos16_boot_blocks",
                "prodos16bootblocks",
            ]
        case .appleIIeBootBlocks:
            return [
                "Apple :2f:2fe Boot Blocks",
                "Apple //e Boot Blocks",
                "Apple IIe Boot Blocks",
                "Apple_IIe_Boot_Blocks",
                "Apple //e Boot",
                "Apple IIe Boot",
                "apple2e_boot_blocks",
            ]
        case .proDOS16Image:
            return [
                "ProDOS16 Image",
                "ProDOS16.Image",
                "prodos16_image",
                "prodos16image",
            ]
        }
    }
}

// MARK: - Discovered Boot File Info

/// Metadata describing a discovered or configured Apple II `a2boot` file on disk.
public struct A2BootFileInfo: Sendable, Equatable, Identifiable, Codable {
    /// Boot file kind (`0x01`, `0x02`, or `0x03`).
    public let kind: A2BootFileKind
    /// Actual filename on disk (e.g. `"ProDOS16 Boot Blocks"` or `"Apple :2f:2fe Boot Blocks"`).
    public let fileName: String
    /// Relative path inside the `a2boot` boot directory (or full path for explicit overrides).
    public let relativePath: String
    /// File length in bytes.
    public let sizeBytes: UInt64
    /// Number of 512-byte ProDOS blocks (`ceil(sizeBytes / 512)`).
    public let blockCount: UInt32
    /// NBP entity type advertised for this boot file (`"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"`).
    public let nbpType: String

    public var id: UInt8 { kind.rawValue }

    /// Create a discovered Apple II boot file descriptor.
    public init(
        kind: A2BootFileKind,
        fileName: String,
        relativePath: String,
        sizeBytes: UInt64
    ) {
        self.kind = kind
        self.fileName = fileName
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        let blocks = (sizeBytes + UInt64(A2BootConstants.blockSize - 1)) / UInt64(A2BootConstants.blockSize)
        self.blockCount = UInt32(min(blocks, UInt64(UInt32.max)))
        self.nbpType = kind.nbpType
    }
}

// MARK: - a2boot Request & Response Wire Codec

/// Decoded `a2boot` ATP `TReq` boot-block request.
///
/// Wire encoding inside the 4-byte ATP User Bytes field (Netatalk `contrib/a2boot/a2boot.c`
/// lines 225–249; Apple //e Workstation Card `NetBoot_LC.s` `ATPparms`):
/// ```
/// userBytes[0]: Boot file / stage selector (0x01=ProDOS16 Boot Blocks, 0x02=Apple //e Boot, 0x03=ProDOS16 Image)
/// userBytes[1]: 16-bit block number LOW byte  (6502 / 65816 little-endian)
/// userBytes[2]: 16-bit block number HIGH byte (6502 / 65816 little-endian)
/// userBytes[3]: Reserved (0x00)
/// ```
public struct A2BootRequest: Sendable, Equatable {
    /// Raw boot file selector byte from ATP user byte 0.
    public let rawKindByte: UInt8
    /// Validated boot file kind (`0x01`, `0x02`, or `0x03`), or `nil` for unknown selectors.
    public let kind: A2BootFileKind?
    /// 16-bit ProDOS block number (6502/65816 little-endian from ATP user bytes `1..2`).
    public let blockNumber: UInt16
    /// Reserved ATP user byte 3 (normally `0x00`).
    public let reservedByte: UInt8

    /// Create an `a2boot` block request.
    public init(kind: A2BootFileKind, blockNumber: UInt16, reservedByte: UInt8 = 0) {
        self.rawKindByte = kind.rawValue
        self.kind = kind
        self.blockNumber = blockNumber
        self.reservedByte = reservedByte
    }

    /// Create an `a2boot` request from the user bytes of an ATP `TReq`.
    public init(atp: ATPHeader) {
        self.rawKindByte = atp.userByte(0)
        self.kind = A2BootFileKind(rawValue: atp.userByte(0))
        // Little-endian 6502/65816 16-bit block number in userBytes[1] (low) and userBytes[2] (high).
        // Matches Netatalk `a2boot.c`: `fileoff = ((req & 0x00ff0000) >> 7) | ((req & 0x0000ff00) << 9)`
        // and `NetBoot_LC.s`: `BlkNum: .word $0000`.
        self.blockNumber = UInt16(atp.userByte(1)) | (UInt16(atp.userByte(2)) << 8)
        self.reservedByte = atp.userByte(3)
    }

    /// Byte offset into the target boot file (`UInt64(blockNumber) * 512`).
    public var fileOffset: UInt64 {
        UInt64(blockNumber) * UInt64(A2BootConstants.blockSize)
    }

    /// Encode this request into the 4-byte ATP `TReq` User Bytes.
    public var userBytes: UInt32 {
        ATPHeader.userBytes(
            rawKindByte,
            UInt8(blockNumber & 0xFF),
            UInt8((blockNumber >> 8) & 0xFF),
            reservedByte
        )
    }

    /// Build a complete ATP `TReq` packet ready to transmit over DDP protocol type 3.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.* Ch. 9 p. 9-15 and `AGENTS.md`:
    /// `EOM` is NEVER set on `TReq`; `bitmap` defaults to `0x01` (single 512-byte block response).
    public func encodeATPPacket(
        transactionID: UInt16,
        exactlyOnce: Bool = false,
        bitmap: UInt8 = 0x01
    ) -> Data {
        ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: userBytes,
            payload: Data(),
            exactlyOnce: exactlyOnce,
            bitmap: bitmap
        )
    }
}

/// Wire response produced by an `a2boot` server for a single 512-byte block request.
///
/// Verified against Apple //e Workstation Card `NetBoot_LC.s` (`BDS` & `ATPBoot`:
/// `Status: .dword $00000000 ; returned user bytes, first byte = 1 if EOF`) and
/// Netatalk `contrib/a2boot/a2boot.c` (lines 55–56, 250–291: `iov_len = 4 + 512`).
public enum A2BootResponse: Sendable, Equatable {
    /// Full 512-byte ProDOS boot block (`userBytes[0] == 0x00` `TL_OK`).
    case block(Data)
    /// End-of-file reached (`userBytes[0] == 0x01` `TL_EOF`), carrying any partial trailing bytes
    /// zero-padded to 512 bytes on the wire.
    case eof(partialData: Data)
    /// Invalid/unrecognized boot selector (`userBytes[0] == 0x01` `TL_EOF`), carrying a
    /// Pascal-length-prefixed ASCII error string zero-padded to 512 bytes (matching `a2boot.c`).
    case badRequest(message: String)

    /// Status code placed in ATP response User Byte 0 (`0x00` = OK, `0x01` = EOF/error).
    public var statusByte: UInt8 {
        switch self {
        case .block:      return A2BootConstants.statusOK
        case .eof:        return A2BootConstants.statusEOF
        case .badRequest: return A2BootConstants.statusEOF
        }
    }

    /// 4-byte ATP `TResp` User Bytes (`statusByte, 0, 0, 0`).
    public var userBytes: UInt32 {
        ATPHeader.userBytes(statusByte, 0x00, 0x00, 0x00)
    }

    /// Exact 512-byte ATP data payload for this response.
    public var wirePayload512: Data {
        var out = Data(count: A2BootConstants.blockSize)
        switch self {
        case .block(let data), .eof(let data):
            let copyCount = min(data.count, A2BootConstants.blockSize)
            if copyCount > 0 {
                out.replaceSubrange(0..<copyCount, with: data.prefix(copyCount))
            }
        case .badRequest(let message):
            // Matches Netatalk `a2boot.c` lines 252–253:
            // `*(buf + 4) = strlen(bad); strcpy(buf + 5, bad);` (Pascal string inside 512B buffer).
            let utf8 = Array(message.utf8.prefix(min(255, A2BootConstants.blockSize - 2)))
            out[0] = UInt8(utf8.count)
            for i in 0..<utf8.count {
                out[1 + i] = utf8[i]
            }
        }
        return out
    }

    /// Encode a complete ATP `TResp` packet (8-byte ATP header + 512-byte data = 520 bytes)
    /// per *Inside AppleTalk, 2nd Ed.* Ch. 9 Fig. 9-7 (p. 9-14).
    public func encodeATPPacket(
        transactionID: UInt16,
        sequence: UInt8 = 0,
        endOfMessage: Bool = true
    ) -> Data {
        ATPPacketBuilder.responsePacket(
            transactionID: transactionID,
            sequenceNumber: sequence,
            userBytes: userBytes,
            payload: wirePayload512,
            endOfMessage: endOfMessage
        )
    }

    /// Decode an incoming ATP `TResp` packet into `(isEOF, blockData)` for client & test consumers.
    public static func parse(atpPacket: Data) -> (header: ATPHeader, isEOF: Bool, payload: Data)? {
        guard let header = ATPHeader(data: atpPacket), header.isResponse else {
            return nil
        }
        return (header, isEOF(header), header.payload)
    }

    /// Whether a response says that the file has ended. The Apple //e Workstation Card
    /// (`NetBoot_LC.s`: `lda Status`) tests byte 0 of the returned user bytes.
    static func isEOF(_ response: ATPHeader) -> Bool {
        response.userByte(0) != A2BootConstants.statusOK
    }
}

// MARK: - Pure Stage 0–2 Boot Block Store

/// In-memory repository of loaded Apple II `a2boot` boot files (`ProDOS16 Boot Blocks`,
/// `Apple //e Boot Blocks`, and `ProDOS16 Image`) supporting pure, non-blocking 512-byte
/// block slicing and host folder discovery.
///
/// Loading the small Stage 0–2 boot files (typically 1 KiB–256 KiB total) into memory
/// prevents any blocking POSIX file reads on Swift's cooperative thread pool while serving
/// latency-sensitive LocalTalk / EtherTalk ATP boot requests.
public struct A2BootBlockStore: Sendable, Equatable {
    /// Loaded boot file payloads keyed by ``A2BootFileKind``.
    public var files: [A2BootFileKind: Data]
    /// Metadata for each loaded boot file, ordered by ``A2BootFileKind/rawValue``.
    public var metadata: [A2BootFileInfo]

    /// Create a block store directly from in-memory payloads (useful for unit tests and synthesis).
    public init(files: [A2BootFileKind: Data] = [:], metadata: [A2BootFileInfo]? = nil) {
        self.files = files
        if let metadata {
            self.metadata = metadata.sorted { $0.kind.rawValue < $1.kind.rawValue }
        } else {
            self.metadata = A2BootFileKind.allCases.compactMap { kind in
                guard let data = files[kind] else { return nil }
                return A2BootFileInfo(
                    kind: kind,
                    fileName: kind.displayName,
                    relativePath: kind.displayName,
                    sizeBytes: UInt64(data.count)
                )
            }
        }
    }

    /// NBP entity types that should be registered based on which boot files are currently loaded.
    public var registeredNBPTypes: [String] {
        A2BootFileKind.allCases.compactMap { kind in
            files[kind] != nil ? kind.nbpType : nil
        }
    }

    /// Serve a single `a2boot` ATP request from this store, returning a 512-byte `.block`,
    /// `.eof`, or `.badRequest` response.
    ///
    /// Matches Netatalk `contrib/a2boot/a2boot.c` `a2bootreq()` (lines 265–292):
    /// - Unknown `kindByte` -> `.badRequest(message: "Bad request!")` (`statusEOF`).
    /// - Missing file or `offset >= file.count` -> `.eof(partialData: Data())` (`statusEOF`).
    /// - Short final block (`0 < remaining < 512`) -> `.eof(partialData: tail)` (`statusEOF`,
    ///   zero-padded to 512 bytes so stale buffer contents never leak).
    /// - Full 512-byte block -> `.block(slice)` (`statusOK`).
    public func handle(request: A2BootRequest) -> A2BootResponse {
        guard let kind = request.kind else {
            return .badRequest(message: A2BootConstants.badRequestMessage)
        }
        guard let fileData = files[kind] else {
            return .eof(partialData: Data())
        }
        let offsetU64 = request.fileOffset
        let fileLenU64 = UInt64(fileData.count)
        guard offsetU64 < fileLenU64 else {
            return .eof(partialData: Data())
        }
        let start = Int(offsetU64)
        let remaining = fileData.count - start
        if remaining < A2BootConstants.blockSize {
            // Partial trailing block (< 512 bytes): Netatalk returns TL_EOF with the partial bytes.
            let tail = Data(fileData[(fileData.startIndex + start)..<fileData.endIndex])
            return .eof(partialData: tail)
        }
        let end = start + A2BootConstants.blockSize
        let slice = Data(fileData[(fileData.startIndex + start)..<(fileData.startIndex + end)])
        return .block(slice)
    }

    /// Discover and load Apple II `a2boot` files from `bootDirectory` (plus an optional `a2boot/`
    /// subfolder and any explicit per-file overrides).
    ///
    /// Performs bounded synchronous reads only for the three small Stage 0–2 boot files
    /// (capped at 4 MiB each to protect against accidentally pointing at huge disk images).
    public static func load(
        fromDirectory bootDirectory: URL?,
        proDOS16BootBlocksOverride: URL? = nil,
        appleIIeBootBlocksOverride: URL? = nil,
        proDOS16ImageOverride: URL? = nil
    ) -> A2BootBlockStore {
        let fm = FileManager.default
        let maxBootFileBytes: UInt64 = 4 * 1024 * 1024

        let overrides: [A2BootFileKind: URL?] = [
            .proDOS16BootBlocks: proDOS16BootBlocksOverride,
            .appleIIeBootBlocks: appleIIeBootBlocksOverride,
            .proDOS16Image: proDOS16ImageOverride,
        ]

        func isExistingDirectory(_ url: URL) -> Bool {
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }

        func isExistingRegularFile(_ url: URL) -> Bool {
            guard fm.fileExists(atPath: url.path) else { return false }
            return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }

        // Search both `bootDirectory` directly and `<bootDirectory>/a2boot` (Netatalk convention).
        var searchDirs: [(url: URL, prefix: String)] = []
        if let dir = bootDirectory {
            let sub = dir.appendingPathComponent("a2boot", isDirectory: true)
            if isExistingDirectory(sub) {
                searchDirs.append((sub, "a2boot/"))
            }
            if isExistingDirectory(dir) {
                searchDirs.append((dir, ""))
            }
        }

        var loadedFiles: [A2BootFileKind: Data] = [:]
        var loadedMeta: [A2BootFileInfo] = []

        for kind in A2BootFileKind.allCases {
            var resolved: (url: URL, rel: String)? = nil

            if let explicit = overrides[kind] ?? nil {
                if isExistingRegularFile(explicit) {
                    resolved = (explicit, explicit.lastPathComponent)
                }
            }

            if resolved == nil {
                outer: for (dirURL, prefix) in searchDirs {
                    // First try exact candidate filenames.
                    for candidate in kind.candidateFileNames {
                        let candidateURL = dirURL.appendingPathComponent(candidate, isDirectory: false)
                        if isExistingRegularFile(candidateURL) {
                            resolved = (candidateURL, prefix + candidate)
                            break outer
                        }
                    }
                    // Fallback: case-insensitive filename scan of directory entries.
                    if let entries = try? fm.contentsOfDirectory(
                        at: dirURL,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    ) {
                        let lowerCandidates = Set(kind.candidateFileNames.map { $0.lowercased() })
                        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                            let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                            guard !isDir else { continue }
                            if lowerCandidates.contains(entry.lastPathComponent.lowercased()) {
                                resolved = (entry, prefix + entry.lastPathComponent)
                                break outer
                            }
                        }
                    }
                }
            }

            if let (url, relPath) = resolved {
                let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                if size > 0 && size <= maxBootFileBytes, let data = try? Data(contentsOf: url) {
                    loadedFiles[kind] = data
                    loadedMeta.append(A2BootFileInfo(
                        kind: kind,
                        fileName: url.lastPathComponent,
                        relativePath: relPath,
                        sizeBytes: UInt64(data.count)
                    ))
                }
            }
        }

        return A2BootBlockStore(files: loadedFiles, metadata: loadedMeta)
    }
}

// MARK: - Configuration, Activity & Snapshot Models (WASI-Safe)

/// Configuration for the Apple IIgs / Apple IIe `a2boot` AppleTalk diskless boot responder
/// and paired AFP 1.1/2.0 ProDOS/GS/OS file server.
public struct A2BootConfiguration: Sendable, Equatable {
    /// Whether the Apple IIgs / IIe `a2boot` responder is enabled (default `false`).
    public var isEnabled: Bool
    /// Directory containing `ProDOS16 Boot Blocks`, `Apple //e Boot Blocks` (or `Apple :2f:2fe Boot Blocks`),
    /// and `ProDOS16 Image`. When `nil`, falls back to `<imagesDirectory>/a2boot` or `<imagesDirectory>`.
    public var bootDirectory: URL?
    /// AppleTalk interface or transport spec (`"en0"`, `"vmenet0"`, `"ltoudp:239.192.76.84:1954"`,
    /// `"tashtalk:/dev/cu.usbserial-..."`). Empty uses platform default (`"en0"` / `"eth0"`).
    public var appleTalkInterface: String
    /// NBP Object name advertised alongside `"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"`,
    /// and `"AFPServer"` (fitted to 32 bytes per *Inside AppleTalk* Ch. 7 p. 7-5).
    public var serverName: String
    /// NBP Zone name (`"*"` registers in the node's local zone per Ch. 7 p. 7-17).
    public var zone: String
    /// Optional explicit DDP socket for `a2boot` ATP requests (defaults to socket `3` per Netatalk `a2boot.c`).
    public var socket: UInt8?
    /// Optional explicit path override for `ProDOS16 Boot Blocks` (boot type `0x01`).
    public var proDOS16BootBlocksPath: URL?
    /// Optional explicit path override for `Apple //e Boot Blocks` (boot type `0x02`).
    public var appleIIeBootBlocksPath: URL?
    /// Optional explicit path override for `ProDOS16 Image` (boot type `0x03`).
    public var proDOS16ImagePath: URL?
    /// Whether to pair an integrated AppleTalk AFP 1.1/2.0 server with ProDOS metadata & `HasConfigInfo`
    /// on the same AppleTalk node/interface so booting Apple IIgs/IIe machines can immediately mount
    /// their ProDOS / GS/OS startup volume after `a2boot` Stage 2.
    public var enableAppleTalkAFP: Bool
    /// Root folder exported by the paired AppleTalk AFP 1.1/2.0 server (defaults to `<bootDirectory>/A2FILES`
    /// if present, otherwise `bootDirectory`).
    public var afpVolumeDirectory: URL?
    /// Volume name advertised in `FPGetSrvrParms` (clamped to 27 MacRoman bytes for AFP 1.1/2.0).
    public var afpVolumeName: String
    /// Allow AFP `"No User Authent"` guest login (required by standard diskless Apple II netboot clients).
    public var afpAllowGuest: Bool
    /// Optional explicit AFP registered-user username for the paired Apple II startup volume.
    ///
    /// Unlike PowerPC BSDP NetBoot, Apple II NetBoot never falls back to built-in default
    /// credentials (`netboot` / `netboot`). Leave `nil` to serve strictly Guest when
    /// ``afpAllowGuest`` is `true`, or provide a custom non-default username and password.
    public var afpUsername: String?
    /// Optional explicit AFP password paired with ``afpUsername`` (clamped to 8 ASCII bytes for
    /// AFP 1.1/2.0 `"Randnum Exchange"` and `"Cleartxt Passwrd"` per *Inside AppleTalk* Ch. 13).
    public var afpPassword: String?

    /// Create an Apple II `a2boot` configuration.
    public init(
        isEnabled: Bool = false,
        bootDirectory: URL? = nil,
        appleTalkInterface: String = "",
        serverName: String = "AfterTalk NetBoot",
        zone: String = "*",
        socket: UInt8? = nil,
        proDOS16BootBlocksPath: URL? = nil,
        appleIIeBootBlocksPath: URL? = nil,
        proDOS16ImagePath: URL? = nil,
        enableAppleTalkAFP: Bool = true,
        afpVolumeDirectory: URL? = nil,
        afpVolumeName: String = A2BootConstants.defaultAFPVolumeName,
        afpAllowGuest: Bool = true,
        afpUsername: String? = nil,
        afpPassword: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.bootDirectory = bootDirectory
        self.appleTalkInterface = appleTalkInterface
        self.serverName = serverName
        self.zone = zone
        self.socket = socket
        self.proDOS16BootBlocksPath = proDOS16BootBlocksPath
        self.appleIIeBootBlocksPath = appleIIeBootBlocksPath
        self.proDOS16ImagePath = proDOS16ImagePath
        self.enableAppleTalkAFP = enableAppleTalkAFP
        self.afpVolumeDirectory = afpVolumeDirectory
        self.afpVolumeName = afpVolumeName
        self.afpAllowGuest = afpAllowGuest
        self.afpUsername = afpUsername
        self.afpPassword = afpPassword
    }
}

/// Audit record of an Apple II `a2boot` boot stage exchange served to an Apple IIgs or Apple IIe client.
public struct A2BootActivityRecord: Sendable, Equatable, Identifiable {
    /// Monotonically increasing record identifier for GUI tables.
    public let id: UInt64
    /// Server timestamp when the milestone occurred.
    public let timestamp: Date
    /// Requester AppleTalk address (`"net.node.socket"`).
    public let clientAddress: String
    /// Target boot stage (`ProDOS16 Boot Blocks`, `Apple //e Boot Blocks`, or `ProDOS16 Image`).
    public let kind: A2BootFileKind?
    /// Stage / hardware label (e.g. `"Apple IIgs Stage 2"` or `"Apple IIe Stage 0/1"`).
    public let stageLabel: String
    /// Number of 512-byte blocks served for this exchange.
    public let blocksServed: UInt32
    /// Total bytes served for this exchange.
    public let bytesServed: UInt64
    /// True once `TL_EOF` (`0x01`) completed the stage transfer.
    public let completed: Bool
    /// Concise detail summary for CLI logs and NetBoot Activity rows.
    public let detail: String

    public init(
        id: UInt64,
        timestamp: Date,
        clientAddress: String,
        kind: A2BootFileKind?,
        stageLabel: String,
        blocksServed: UInt32,
        bytesServed: UInt64,
        completed: Bool,
        detail: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientAddress = clientAddress
        self.kind = kind
        self.stageLabel = stageLabel
        self.blocksServed = blocksServed
        self.bytesServed = bytesServed
        self.completed = completed
        self.detail = detail
    }
}

/// Asynchronous lifecycle and traffic events emitted by ``A2BootServer``.
public enum A2BootServerEvent: Sendable, Equatable {
    /// Responder bound its AppleTalk ATP socket and registered NBP boot names.
    case started(address: String, interface: String, registeredTypes: [String])
    /// Responder served a boot stage milestone (block 0 start or EOF completion).
    case stageActivity(A2BootActivityRecord)
    /// Responder rejected an unknown boot type selector with `Bad request!`.
    case invalidRequest(rawKindByte: UInt8, clientAddress: String)
    /// Responder stopped and released its socket.
    case stopped
}

/// Live status snapshot of the Apple II `a2boot` responder and paired AppleTalk AFP 1.1/2.0 volume.
public struct A2BootServerSnapshot: Sendable, Equatable {
    /// Whether the `a2boot` ATP read loop is active.
    public let isRunning: Bool
    /// NBP server object name.
    public let serverName: String
    /// AppleTalk NBP zone.
    public let zone: String
    /// Active AppleTalk interface label.
    public let interface: String
    /// Bound AppleTalk address (`"net.node.socket"`) while running, or `nil` when stopped.
    public let boundAddress: String?
    /// Currently advertised NBP types (`"Apple //gs"`, `"Apple //e Boot"`, `"ProDOS16 Image"`).
    public let registeredNBPTypes: [String]
    /// Loaded Stage 0–2 boot files.
    public let bootFiles: [A2BootFileInfo]
    /// Total unique 512-byte ATP block requests served (XO retransmissions do not double-count).
    public let blocksServed: UInt64
    /// Total boot-block bytes served.
    public let bytesServed: UInt64
    /// Total boot stages completed (EOF returned to a booting Apple II).
    public let completedBoots: UInt64
    /// Total invalid/unknown boot type requests rejected.
    public let invalidRequests: UInt64
    /// Whether the paired AppleTalk AFP 1.1/2.0 server is running.
    public let afpRunning: Bool
    /// Active AppleTalk AFP sessions connected to the paired Apple II volume.
    public let afpConnectedClients: Int
    /// Most recent client activity records (newest first, capped at 50 entries).
    public let recentActivity: [A2BootActivityRecord]

    public init(
        isRunning: Bool,
        serverName: String,
        zone: String,
        interface: String,
        boundAddress: String?,
        registeredNBPTypes: [String],
        bootFiles: [A2BootFileInfo],
        blocksServed: UInt64,
        bytesServed: UInt64,
        completedBoots: UInt64,
        invalidRequests: UInt64,
        afpRunning: Bool,
        afpConnectedClients: Int,
        recentActivity: [A2BootActivityRecord]
    ) {
        self.isRunning = isRunning
        self.serverName = serverName
        self.zone = zone
        self.interface = interface
        self.boundAddress = boundAddress
        self.registeredNBPTypes = registeredNBPTypes
        self.bootFiles = bootFiles
        self.blocksServed = blocksServed
        self.bytesServed = bytesServed
        self.completedBoots = completedBoots
        self.invalidRequests = invalidRequests
        self.afpRunning = afpRunning
        self.afpConnectedClients = afpConnectedClients
        self.recentActivity = recentActivity
    }
}

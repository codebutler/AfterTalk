// Records.swift
// AfterTalkEmbedKit
//
// The embedder ABI's wire format: every request, response, event and volume
// call is one record, a 16-byte header and an op-specific payload.
//
//     offset  size  field
//          0     4  length   whole record in bytes, header included
//          4     4  id       request id, volume call id (0 in requests: the
//                             module assigns one)
//          8     2  op       EmbedOp
//         10     2  flags    0
//         12     4  status   0 = ok; negative = failure (EmbedStatus, or an
//                             AFP result code such as -5018)
//         16     …  payload
//
// All integers are little-endian. Strings are a u16 byte count and UTF-8.
// File data is raw bytes, never re-encoded.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Operation codes. Requests come from the host through `at_request`;
/// events go to the host through `host_event`; volume calls go to the host
/// through `host_volume_call` and are answered through `at_volume_reply`.
public enum EmbedOp: UInt16, Sendable {
    // Requests (host → module), answered by a response with the same op.
    /// NBP lookup. In: u32 timeout ms, str type ("AFPServer"). Out: u16
    /// count, then per entity: str object, str type, str zone, u16 network,
    /// u8 node, u8 socket.
    case discover = 0x0001
    /// Start the AFP server. In: str server name, u16 volume count, then per
    /// volume: u16 volume ID, u8 flags (bit 0 read-only, bit 1 the host
    /// keeps a Desktop database: dt calls, bit 2 the host can move:
    /// volumeMove), str name. Then, optionally (a record ending after the
    /// volumes keeps the old meaning: guests allowed, no users): u16 options
    /// (bit 0 guests allowed), u16 user count × (str name, u8 n + n password
    /// bytes, n ≤ 8), u16 count × per-volume access (u16 volume ID, u8 flags
    /// bit 0 guests denied, bit 1 read-only for guests, u8 n + n volume
    /// password bytes, n ≤ 8, 0 = none), then optionally u32 tickle
    /// interval ms and u32 session timeout ms (floors 1000 and twice the
    /// interval; default 30 000 / 120 000). Out: u16 network, u8 node.
    case serverStart = 0x0010
    /// Stop the AFP server. In (optional): u32 grace seconds, str message,
    /// u32 reply timeout ms (default 10 000). With a grace period every
    /// session is told the server shuts down in the whole minutes of grace
    /// left (rounded down; 0 under a minute). Then each session answers
    /// ServerGoingDown to new
    /// commands, lets the command in progress finish and reply (or answers
    /// it ServerGoingDown after the reply timeout), closes its forks, and
    /// only then gets CloseSess. Completes once every session has.
    case serverStop = 0x0011
    /// The server's sessions. Out: u16 count × session entry (see
    /// `serverSessionOpened`).
    case serverSessions = 0x0012
    /// Set the server message (FPGetSrvrMsg) and tell every session one is
    /// available. In: str message ("" clears, sends nothing). Out: u16
    /// sessions that acknowledged.
    case serverMessage = 0x0013

    // Client requests. A station holds any number of client sessions at
    // once (to different servers, or several to one); each is named by the
    // u32 session handle `clientConnect` returns. Every other client op's
    // payload starts with that handle. An unknown or released handle fails
    // with `EmbedStatus.noSession`; a handle whose session was lost fails
    // with `EmbedStatus.sessionLost` until `clientDisconnect` releases it.
    // Requests on one handle run one at a time, in the order they were made;
    // requests on different handles run concurrently.
    /// Open a session: FPGetSrvrInfo, then ASP OpenSession. In: u16 network,
    /// u8 node, u8 socket (the server's SLS, from `discover`). Out: u32
    /// handle, str server name, str machine type, u8 count + strs AFP
    /// versions, u8 count + strs UAMs.
    case clientConnect = 0x0020
    /// Log in as guest ("No User Authent"). In: u32 handle.
    case clientLoginGuest = 0x0021
    /// In: u32 handle. Out: u16 count, then per volume: u8 flags (bit 0: has
    /// password), str name.
    case clientVolumes = 0x0022
    /// In: u32 handle, str volume name.
    case clientOpenVolume = 0x0023
    /// List a directory of the open volume. In: u32 handle, str path ("" =
    /// root). Out: u16 count, then per entry: u8 flags (bit 0: directory),
    /// u64 data fork length, u64 resource fork length, str name.
    case clientList = 0x0024
    /// Read a file's data fork. In: u32 handle, str path. Out: the bytes.
    case clientRead = 0x0025
    /// Create a file and write its data fork. In: u32 handle, str path, then
    /// the bytes.
    case clientWrite = 0x0026
    /// In: u32 handle, str path, str new name.
    case clientRename = 0x0027
    /// In: u32 handle, str path.
    case clientDelete = 0x0028
    /// Close the session and release the handle (also a lost one). In: u32
    /// handle. Requests still pending on it fail with `sessionLost`.
    case clientDisconnect = 0x0029
    /// Open a fork with an explicit AFP access mode. In: u32 handle, str
    /// path, u8 resource fork (0/1), u16 access mode (bit 0 read, bit 1
    /// write). Out: u16 fork reference.
    case clientOpenFork = 0x002A
    /// In: u32 handle, u16 fork reference, u32 offset, then the bytes. Out:
    /// u32 offset after them.
    case clientWriteFork = 0x002B
    /// In: u32 handle, u16 fork reference.
    case clientCloseFork = 0x002C
    /// The station's client sessions. No payload. Out: u16 count, then per
    /// session: u32 handle, u8 state (`EmbedSessionState`), u16 network, u8
    /// node, u8 socket (the server's SLS), str server name ("" until known).
    case clientSessions = 0x002D
    /// FPGetSrvrInfo without opening a session. In: u16 network, u8 node, u8
    /// socket. Out: str server name, str machine type, u8 count + strs AFP
    /// versions, u8 count + strs UAMs.
    case clientServerInfo = 0x002E

    // Client ops addressed by volume reference and directory ID (stable).
    // Each starts with u32 handle. Names are single UTF-8 elements, sent
    // as MacRoman (1-31 bytes; an unencodable one is ParamErr, -5019).
    // Dates are raw AFP dates (i32 seconds from 2000-01-01, server clock).
    /// In: u8 UAM (0 No User Authent, 1 Cleartxt Passwrd, 2 Randnum
    /// Exchange, 3 2-Way Randnum exchange), str user, u8 n + n password
    /// bytes (n ≤ 8, sent verbatim). A failed login leaves the session open.
    case clientLogin = 0x002F
    /// In: str volume name, u8 n + n password bytes (0 = none, ≤ 8). Out:
    /// u16 volume ID, u16 attributes, u16 signature, u32 created, u32
    /// modified, u32 backup, u32 bytes free, u32 bytes total, u32 server time.
    case clientOpenVolumeRef = 0x0030
    /// In: u16 volume, u32 dir ID, str name, u16 start index (1-based), u16
    /// max count, u16 max reply size (0 = 4624). Out: u16 n, n entries.
    case clientEnumerate = 0x0031
    /// In: u16 volume, u32 dir ID, str name. Out: one entry.
    case clientGetInfo = 0x0032
    /// In: u16 volume, u32 dir ID, str name, u8 flags (bit 0 resource
    /// fork), u16 access mode. Out: u16 fork ref, u32 fork length.
    case clientForkOpen = 0x0033
    /// In: u16 fork, u32 offset, u32 length (≤ 1 MiB). Out: the bytes.
    case clientForkRead = 0x0034
    /// In: u16 fork, u32 offset, the bytes (≤ 1 MiB). Out: u32 end offset.
    case clientForkWrite = 0x0035
    /// In: u16 fork, u32 length.
    case clientForkSetLength = 0x0036
    /// In: u16 fork.
    case clientForkFlush = 0x0037
    /// In: u16 volume, u32 dir ID, str name.
    case clientCreateFile = 0x0038
    /// In: u16 volume, u32 dir ID, str name. Out: u32 new directory ID.
    case clientCreateDir = 0x0039
    /// In: u16 volume, u32 dir ID, str name.
    case clientDeleteItem = 0x003A
    /// In: u16 volume, u32 dir ID, str name, str new name.
    case clientRenameItem = 0x003B
    /// In: u16 volume, u32 source dir ID, str name, u32 destination dir ID,
    /// str new name ("" keeps the name).
    case clientMove = 0x003C
    /// In: u16 volume, u32 dir ID, str name, u16 bitmap (0 attributes, 2
    /// created, 3 modified, 4 backup, 5 Finder info), u16 attributes, i32
    /// created, i32 modified, i32 backup, 32 bytes Finder info.
    case clientSetInfo = 0x003D
    /// Out: str server message (FPGetSrvrMsg).
    case clientGetServerMessage = 0x003E
    /// In: u16 volume.
    case clientCloseVolume = 0x003F

    // Volume calls (module → host). Every one starts with u16 volume ID, or
    // u32 fork handle for the fork calls.
    /// Out: u16 attributes, u32 creation date, u32 modification date, u64
    /// free bytes, u64 total bytes, u32 block size.
    case volumeInfo = 0x0040
    /// In: u16 volume, u32 directory ID, str path. Out: u16 count, then
    /// that many file infos.
    case volumeEnumerate = 0x0041
    /// In: u16 volume, u32 directory ID, str path. Out: one file info.
    case volumeGetInfo = 0x0042
    /// In: u16 volume, u32 directory ID, str name.
    case volumeCreateFile = 0x0043
    /// In: u16 volume, u32 directory ID, str name. Out: u32 node ID.
    case volumeCreateDirectory = 0x0044
    /// In: u16 volume, u32 directory ID, str path.
    case volumeDelete = 0x0045
    /// In: u16 volume, u32 directory ID, str old path, str new name.
    case volumeRename = 0x0046
    /// In: u16 volume, u32 directory ID, str path, u8 resource fork (0/1),
    /// u16 AFP access mode. Out: u32 fork handle (the host's choice).
    case forkOpen = 0x0047
    /// In: u32 handle, u64 offset, u32 length. Out: the bytes (fewer at EOF).
    case forkRead = 0x0048
    /// In: u32 handle, u64 offset, then the bytes. Out: u64 end offset.
    case forkWrite = 0x0049
    /// In: u32 handle. Out: u64 length.
    case forkGetLength = 0x004A
    /// In: u32 handle, u64 length.
    case forkSetLength = 0x004B
    /// In: u32 handle, u8 reason (0 client FPCloseFork, 1 engine cleanup).
    case forkClose = 0x004C
    /// FPSetFileParms / FPSetDirParms / FPSetFileDirParms. In: u16 volume,
    /// u32 directory ID, str path, u16 bitmap (bit 0 attributes, 2 creation
    /// date, 3 modification date, 5 Finder info), u16 attributes, u32
    /// creation date, u32 modification date, 32 bytes Finder info (each
    /// meaningful only when its bit is set).
    case volumeSetInfo = 0x004D
    /// FPMoveAndRename (only on a volume flagged bit 2). In: u16 volume,
    /// u32 source directory ID, str source name, u32 destination directory
    /// ID, str new name ("" keeps the name).
    case volumeMove = 0x004E

    // Desktop database calls (only on a volume flagged bit 1). A host that
    // declines one answers status -2 or -5024: the server then keeps that
    // data in memory while it runs. Status -5012 means "none".
    /// In: u16 volume, u32 creator, u32 type, u8 icon type. Out: u32 tag, bitmap bytes.
    case dtGetIcon = 0x0050
    /// In: u16 volume, u32 creator, u16 index (1-based). Out: u32 tag, u32 type, u8 icon type, u16 size.
    case dtGetIconInfo = 0x0051
    /// In: u16 volume, u32 creator, u32 type, u8 icon type, u32 tag, bitmap bytes (≤ 4096).
    /// An icon of the same key and another size: answer -5030.
    case dtAddIcon = 0x0052
    /// In: u16 volume, u32 creator, u32 tag, u32 directory ID, str name.
    case dtAddAppl = 0x0053
    /// In: u16 volume, u32 creator, u32 directory ID, str name.
    case dtRemoveAppl = 0x0054
    /// In: u16 volume, u32 creator, u16 index (1-based). Out: u32 tag, u32 directory ID, str name.
    case dtGetAppl = 0x0055
    /// In: u16 volume, u32 node ID. Out: comment bytes (≤ 199).
    case dtGetComment = 0x0056
    /// In: u16 volume, u32 node ID, comment bytes (≤ 199; none removes it).
    case dtSetComment = 0x0057
    /// FPFlush. In: u16 volume. A host that declines (-2 / -5024) writes through (NoErr).
    case volumeFlush = 0x0058
    /// FPFlushFork. In: u32 handle. A host that declines (-2 / -5024) writes through (NoErr).
    case forkFlush = 0x0059

    // Events (module → host).
    /// The response to request `id` is ready for `at_take_response`; the
    /// event's status is the response's.
    case responseReady = 0x0080
    /// A client session ended without `clientDisconnect`. id 0, status
    /// `EmbedStatus.sessionLost`; payload: u32 handle, u8 reason
    /// (`EmbedSessionLoss`). The handle stays allocated (state lost) until
    /// the host releases it with `clientDisconnect`.
    case sessionLost = 0x0081
    /// A server session opened (ASP OpenSess). id 0, status 0, payload one
    /// session entry: u32 session ID, u16 network, u8 node, u8 socket (the
    /// workstation's), u8 flags (bit 0 logged in, bit 1 guest), str user,
    /// u16 open forks, u8 count + strs open volumes, u64 connected since
    /// (Unix milliseconds).
    case serverSessionOpened = 0x0082
    /// A server session closed. id 0, status 0, payload u32 session ID, u8
    /// reason (1 the client closed it, 2 timed out, 3 the server stopped).
    case serverSessionClosed = 0x0083
    /// The server of a client session sent an ASP Attention (AFP 2.1
    /// attention code). id 0, status 0; payload: u32 handle, u16 raw code,
    /// u16 minutes (its low 12 bits; 0xFFF cancels), u8 flags
    /// (`EmbedAttentionFlags`). Reported once per attention.
    case clientAttention = 0x0084
}

/// A client session's state in `clientSessions`.
public enum EmbedSessionState: UInt8, Sendable {
    case connecting = 0
    case open = 1
    case lost = 2
}

/// Why a session was lost (`sessionLost` event).
public enum EmbedSessionLoss: UInt8, Sendable {
    /// The server closed it (ASP CloseSess: server stopped or shut down).
    case closedByServer = 1
    /// Nothing arrived from the server for the ASP session maintenance
    /// timeout (2 minutes): the server or the network went away.
    case timedOut = 2
}

/// The `clientAttention` event's flags, from the attention code's top bits.
public struct EmbedAttentionFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// Bit 15: the server is shutting down in `minutes`.
    public static let shutdown = EmbedAttentionFlags(rawValue: 1 << 0)
    /// Bit 14: the server crashed.
    public static let crash = EmbedAttentionFlags(rawValue: 1 << 1)
    /// Bit 13: a server message is available (`clientGetServerMessage`).
    public static let serverMessage = EmbedAttentionFlags(rawValue: 1 << 2)
    /// Bit 12: the server is disconnecting this session.
    public static let disconnect = EmbedAttentionFlags(rawValue: 1 << 3)

    public init(code: UInt16) {
        var flags: EmbedAttentionFlags = []
        if code & 0x8000 != 0 { flags.insert(.shutdown) }
        if code & 0x4000 != 0 { flags.insert(.crash) }
        if code & 0x2000 != 0 { flags.insert(.serverMessage) }
        if code & 0x1000 != 0 { flags.insert(.disconnect) }
        self = flags
    }
}

/// Failure statuses that are not AFP result codes.
public enum EmbedStatus: Int32, Sendable {
    case ok = 0
    /// The record is shorter than its header or its payload is malformed.
    case malformed = -1
    /// Unknown op.
    case unknownOp = -2
    /// The op does not apply now (no station, server already running or
    /// not running, too many sessions, no free socket).
    case badState = -3
    /// The operation failed for a reason other than an AFP result code; the
    /// payload is a UTF-8 message.
    case failed = -4
    /// Nothing answered in time.
    case timedOut = -5
    /// The session handle is unknown or was released.
    case noSession = -6
    /// The handle's session was lost (or closed while the request waited).
    case sessionLost = -7
}

/// One record: header fields and payload.
public struct EmbedRecord: Sendable, Equatable {
    public static let headerSize = 16

    public var id: UInt32
    public var op: UInt16
    public var status: Int32
    public var payload: [UInt8]

    public init(id: UInt32 = 0, op: UInt16, status: Int32 = 0, payload: [UInt8] = []) {
        self.id = id
        self.op = op
        self.status = status
        self.payload = payload
    }

    public init(id: UInt32 = 0, op: EmbedOp, status: Int32 = 0, payload: [UInt8] = []) {
        self.init(id: id, op: op.rawValue, status: status, payload: payload)
    }

    /// Decode a record; nil if it is shorter than its header or its length
    /// field disagrees with `bytes`.
    public init?(decoding bytes: some Collection<UInt8>) {
        let bytes = Array(bytes)
        guard bytes.count >= Self.headerSize else { return nil }
        var reader = RecordReader(bytes)
        guard let length = try? reader.u32(), Int(exactly: length) == bytes.count,
              let id = try? reader.u32(), let op = try? reader.u16(),
              (try? reader.u16()) != nil, let status = try? reader.i32() else { return nil }
        self.init(id: id, op: op, status: status, payload: Array(bytes[Self.headerSize...]))
    }

    public func encoded() -> [UInt8] {
        var writer = RecordWriter()
        // A record never exceeds a wasm32 address space; refuse rather than
        // write a length that disagrees with the bytes.
        writer.u32(UInt32(exactly: Self.headerSize + payload.count) ?? UInt32.max)
        writer.u32(id)
        writer.u16(op)
        writer.u16(0)
        writer.i32(status)
        writer.bytes(payload)
        return writer.buffer
    }
}

/// Appends little-endian fields.
public struct RecordWriter: Sendable {
    public private(set) var buffer: [UInt8] = []

    public init() {}

    public mutating func u8(_ value: UInt8) { buffer.append(value) }
    public mutating func u16(_ value: UInt16) { append(value) }
    public mutating func u32(_ value: UInt32) { append(value) }
    public mutating func u64(_ value: UInt64) { append(value) }
    public mutating func i32(_ value: Int32) { append(UInt32(bitPattern: value)) }
    public mutating func bool(_ value: Bool) { buffer.append(value ? 1 : 0) }

    /// A u16 byte count, then the UTF-8 bytes (truncated to 65535).
    public mutating func string(_ value: String) {
        let utf8 = Array(value.utf8.prefix(Int(UInt16.max)))
        u16(UInt16(utf8.count))
        buffer.append(contentsOf: utf8)
    }

    /// Raw bytes with no count: the rest of the payload.
    public mutating func bytes(_ value: some Sequence<UInt8>) {
        buffer.append(contentsOf: value)
    }

    private mutating func append<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { buffer.append(contentsOf: $0) }
    }
}

/// Reads little-endian fields; every read throws `RecordError.truncated`
/// past the end.
public struct RecordReader: Sendable {
    private let bytes: [UInt8]
    public private(set) var offset = 0

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    public var remaining: Int { bytes.count - offset }

    public mutating func u8() throws -> UInt8 { try read(UInt8.self) }
    public mutating func u16() throws -> UInt16 { try read(UInt16.self) }
    public mutating func u32() throws -> UInt32 { try read(UInt32.self) }
    public mutating func u64() throws -> UInt64 { try read(UInt64.self) }
    public mutating func i32() throws -> Int32 { Int32(bitPattern: try read(UInt32.self)) }
    public mutating func bool() throws -> Bool { try u8() != 0 }

    public mutating func string() throws -> String {
        let count = Int(try u16())
        guard remaining >= count else { throw RecordError.truncated }
        defer { offset += count }
        return String(decoding: bytes[offset..<offset + count], as: UTF8.self)
    }

    /// `count` raw bytes.
    public mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw RecordError.truncated }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    /// The rest of the payload.
    public mutating func rest() -> [UInt8] {
        defer { offset = bytes.count }
        return Array(bytes[offset...])
    }

    private mutating func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { throw RecordError.truncated }
        var value: T = 0
        for index in 0..<size {
            value |= T(bytes[offset + index]) << (8 * index)
        }
        offset += size
        return value
    }
}

/// A record ends before its fields do.
public enum RecordError: Error, Sendable {
    case truncated
}

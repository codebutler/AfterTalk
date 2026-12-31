// AFPWire.swift
// AFPProtocol
//
// AFP 2.1 command blocks and replies as byte arrays, for clients that pass
// names, passwords and parameters through verbatim (an embedder's client
// ops). Every builder takes names already encoded (MacRoman) and validated;
// every parser reads only inside its reply and throws ParamErr on anything
// malformed (a short reply, an entry whose length or name offset points
// outside it, a bitmap that is not the one asked for), never traps.
//
// Layouts: Inside AppleTalk 2nd ed. ch. 13 and the AFP 2.1 additions.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// A user authentication method, by its embed number.
public enum AFPLoginMethod: UInt8, Sendable, CaseIterable {
    case guest = 0
    case cleartext = 1
    case randnum = 2
    case twoWayRandnum = 3
    case dhcast128 = 4
    case dhx2 = 5

    /// The UAM string AFP defines for it.
    public var uamName: String {
        switch self {
        case .guest: "No User Authent"
        case .cleartext: "Cleartxt Passwrd"
        case .randnum: "Randnum Exchange"
        case .twoWayRandnum: "2-Way Randnum exchange"
        case .dhcast128: "DHCAST128"
        case .dhx2: "DHX2"
        }
    }

    /// The method a person means by `name`: a short name such as `2way`, or AFP's UAM string.
    /// Case, spaces, hyphens and underscores don't matter.
    public init?(name: String) {
        switch name.lowercased().filter({ !$0.isWhitespace && $0 != "-" && $0 != "_" }) {
        case "guest", "nouserauthent": self = .guest
        case "cleartext", "cleartxt", "cleartxtpasswrd", "cleartextpassword": self = .cleartext
        case "randnum", "randnumexchange": self = .randnum
        case "2way", "twoway", "2wayrandnum", "twowayrandnum", "2wayrandnumexchange": self = .twoWayRandnum
        case "dhcast128", "dhx": self = .dhcast128
        case "dhx2": self = .dhx2
        default: return nil
        }
    }
}

/// One file or directory's parameters as FPEnumerate and FPGetFileDirParms
/// return them, with dates as the raw AFP values (signed seconds from
/// 2000-01-01 in the server's clock) and the name as raw MacRoman bytes.
public struct AFPEntry: Sendable, Equatable {
    public var nodeID: UInt32 = 0
    public var parentID: UInt32 = 0
    public var isDirectory = false
    public var attributes: UInt16 = 0
    public var created: Int32 = 0
    public var modified: Int32 = 0
    public var backup: Int32 = 0
    public var finderInfo = [UInt8](repeating: 0, count: 32)
    public var dataLength: UInt32 = 0
    public var resourceLength: UInt32 = 0
    public var offspring: UInt16 = 0
    public var ownerID: UInt32 = 0
    public var groupID: UInt32 = 0
    public var accessRights: UInt32 = 0
    public var name: [UInt8] = []

    public init() {}
}

/// The volume parameters FPOpenVol returns for `AFPWire.openVolumeBitmap`.
public struct AFPOpenedVolume: Sendable, Equatable {
    public var volumeID: UInt16
    public var attributes: UInt16
    public var signature: UInt16
    public var created: Int32
    public var modified: Int32
    public var backup: Int32
    public var bytesFree: UInt32
    public var bytesTotal: UInt32
}

public enum AFPWire {
    /// The ASP quantum: the most data one ATP transaction carries (8 × 578).
    public static let quantum = 4624

    /// File bitmap: every AFP 2.x file parameter but the short name
    /// (attributes, parent, dates, Finder info, long name, node ID, fork
    /// lengths).
    public static let fileBitmap: UInt16 = 0x077F
    /// Directory bitmap: every AFP 2.x directory parameter but the short
    /// name (… node ID, offspring count, owner, group, access rights).
    public static let directoryBitmap: UInt16 = 0x1F7F
    /// FPOpenVol: attributes, signature, three dates, volume ID, bytes free,
    /// bytes total.
    public static let openVolumeBitmap: UInt16 = 0x00FF
    /// Settable FPSetFileDirParms bits: attributes, three dates, Finder info.
    public static let settableBitmap: UInt16 = 0x003D

    static var paramErr: AFPError { AFPError.afpError(code: AFPResultCode.paramErr.rawValue) }

    // MARK: - Names

    /// A name element as AFP carries it: MacRoman, no NUL, `minimum`...`limit`
    /// bytes. Anything else is ParamErr (an unencodable character too: a name
    /// is never silently replaced).
    public static func name(_ string: String, minimum: Int = 1, limit: Int = 31) throws -> [UInt8] {
        if string.isEmpty {
            guard minimum == 0 else { throw paramErr }
            return []
        }
        guard let encoded = MacRomanCodec.encode(string) else { throw paramErr }
        let bytes = [UInt8](encoded)
        guard bytes.count >= minimum, bytes.count <= limit, !bytes.contains(0) else { throw paramErr }
        return bytes
    }

    // MARK: - Builders

    /// A command block, appended field by field (big-endian).
    private struct Block {
        var bytes: [UInt8]

        init(_ command: UInt8, _ second: UInt8 = 0) { bytes = [command, second] }
        init(command: UInt8) { bytes = [command] }

        mutating func u8(_ v: UInt8) { bytes.append(v) }
        mutating func u16(_ v: UInt16) { bytes.append(UInt8(v >> 8)); bytes.append(UInt8(v & 0xFF)) }
        mutating func u32(_ v: UInt32) { u16(UInt16(v >> 16)); u16(UInt16(v & 0xFFFF)) }
        mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
        mutating func raw(_ v: [UInt8]) { bytes.append(contentsOf: v) }
        /// A Pascal string (at most 255 bytes).
        mutating func pstr(_ v: [UInt8]) {
            let kept = v.prefix(255)
            u8(UInt8(truncatingIfNeeded: kept.count))
            bytes.append(contentsOf: kept)
        }
        /// A long-name pathname: type 2 and the Pascal string.
        mutating func path(_ name: [UInt8]) { u8(2); pstr(name) }
        mutating func alignEven() { if bytes.count % 2 != 0 { bytes.append(0) } }
    }

    private static func ascii(_ string: String) -> [UInt8] {
        [UInt8](MacRomanCodec.encodeWithReplacement(string))
    }

    /// A password as AFP sends it: 8 bytes, null-padded.
    public static func paddedPassword(_ password: [UInt8]) -> [UInt8] {
        var bytes = Array(password.prefix(8))
        while bytes.count < 8 { bytes.append(0) }
        return bytes
    }

    /// The Randnum DES key: the password null-padded to 8 bytes; for 2-Way
    /// Randnum each byte shifted left one bit (AFP 2.1).
    public static func desKey(_ password: [UInt8], shift: Bool) -> [UInt8] {
        paddedPassword(password).map { shift ? $0 << 1 : $0 }
    }

    /// FPLogin: command, AFP version, UAM, then for the password UAMs the
    /// user name and, for Cleartxt Passwrd, a pad to an even offset and the
    /// 8-byte password. No pad follows the command byte.
    public static func login(version: String, uam: String, user: [UInt8]?, password: [UInt8]?) -> [UInt8] {
        var block = Block(command: 0x12)
        block.pstr(ascii(version))
        block.pstr(ascii(uam))
        if let user { block.pstr(user) }
        if let password {
            block.alignEven()
            block.raw(paddedPassword(password))
        }
        return block.bytes
    }

    /// FPLoginCont: command, pad, the server's ID, the 8-byte answer and,
    /// for 2-Way Randnum, the workstation's 8-byte random number.
    public static func loginCont(id: UInt16, answer: [UInt8], clientRandom: [UInt8]?) -> [UInt8] {
        var block = Block(0x13)
        block.u16(id)
        block.raw(answer)
        if let clientRandom { block.raw(clientRandom) }
        return block.bytes
    }

    /// FPLoginCont with an arbitrary UAM payload (used by DHX2 and DHCAST128).
    public static func loginCont(id: UInt16, payload: [UInt8]) -> [UInt8] {
        var block = Block(0x13)
        block.u16(id)
        block.raw(payload)
        return block.bytes
    }

    /// FPLogin with username padded to even boundary and optional trailing UAM payload
    /// (empty for DHX2, 16-byte Ma for DHCAST128).
    public static func loginDHX(version: String, uam: String, user: [UInt8], trailingAuthInfo: [UInt8] = []) -> [UInt8] {
        var block = Block(command: 0x12)
        block.pstr(ascii(version))
        block.pstr(ascii(uam))
        block.pstr(user)
        block.alignEven()
        if !trailingAuthInfo.isEmpty {
            block.raw(trailingAuthInfo)
        }
        return block.bytes
    }

    /// FPLoginExt (0x3F) for AFP 3.0+ logins with UTF-8 username and optional UAM payload.
    public static func loginExt(version: String, uam: String, userUTF8: [UInt8], userAuthInfo: [UInt8] = []) -> [UInt8] {
        var block = Block(0x3F)
        block.u16(0) // Flags
        block.pstr(ascii(version))
        block.pstr(ascii(uam))
        // UserName: typed UTF-8 name (type 3 + 2-byte big-endian length + bytes)
        let kept = Array(userUTF8.prefix(Int(UInt16.max)))
        block.u8(3)
        block.u16(UInt16(kept.count))
        block.raw(kept)
        // PathName (directory service name): empty UTF-8 name (type 3 + length 0)
        block.u8(3)
        block.u16(0)
        if !userAuthInfo.isEmpty {
            block.alignEven()
            block.raw(userAuthInfo)
        }
        return block.bytes
    }

    public static func logout() -> [UInt8] { Block(0x14).bytes }

    /// Encode an `FPChangePassword` (`0x24` / `36`) command block with raw MacRoman `user`
    /// and UAM-specific `userAuthInfo` bytes.
    ///
    /// Wire layout (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-59; `ASIP 6.2.0 @ 1007a9e8`;
    /// `uamc -4096 :: FUN_00000ba2`): `[0x24, 0x00] | pstr(uam) | [evenPad] | pstr(user) | [evenPad] | userAuthInfo`.
    public static func changePassword(uam: String, user: [UInt8], userAuthInfo: [UInt8]) -> [UInt8] {
        var block = Block(0x24)
        block.pstr(ascii(uam))
        block.alignEven()
        block.pstr(user)
        block.alignEven()
        block.raw(userAuthInfo)
        return block.bytes
    }

    public static func getServerParams() -> [UInt8] { Block(0x10).bytes }

    /// FPOpenVol: bitmap, volume name, then (when there is one) a pad to an
    /// even offset and the 8-byte volume password.
    public static func openVolume(name: [UInt8], password: [UInt8]?) -> [UInt8] {
        var block = Block(0x18)
        block.u16(openVolumeBitmap)
        block.pstr(name)
        if let password {
            block.alignEven()
            block.raw(paddedPassword(password))
        }
        return block.bytes
    }

    public static func closeVolume(_ volume: UInt16) -> [UInt8] {
        var block = Block(0x02)
        block.u16(volume)
        return block.bytes
    }

    /// Volume ID and directory ID after the command and pad.
    private static func at(_ command: UInt8, _ flag: UInt8 = 0, volume: UInt16, directory: UInt32) -> Block {
        var block = Block(command, flag)
        block.u16(volume)
        block.u32(directory)
        return block
    }

    public static func enumerate(
        volume: UInt16, directory: UInt32, name: [UInt8], startIndex: UInt16, count: UInt16, maxReply: UInt16
    ) -> [UInt8] {
        var block = at(0x09, volume: volume, directory: directory)
        block.u16(fileBitmap)
        block.u16(directoryBitmap)
        block.u16(count)
        block.u16(startIndex)
        block.u16(maxReply)
        block.path(name)
        return block.bytes
    }

    public static func getFileDirParams(volume: UInt16, directory: UInt32, name: [UInt8]) -> [UInt8] {
        var block = at(0x22, volume: volume, directory: directory)
        block.u16(fileBitmap)
        block.u16(directoryBitmap)
        block.path(name)
        return block.bytes
    }

    /// FPOpenFork asking only for the opened fork's length.
    public static func openFork(volume: UInt16, directory: UInt32, name: [UInt8], resource: Bool, accessMode: UInt16) -> [UInt8] {
        var block = at(0x1A, resource ? 0x80 : 0, volume: volume, directory: directory)
        block.u16(forkLengthBit(resource: resource))
        block.u16(accessMode)
        block.path(name)
        return block.bytes
    }

    static func forkLengthBit(resource: Bool) -> UInt16 { resource ? 0x0400 : 0x0200 }

    private static func forkCommand(_ command: UInt8, _ fork: UInt16) -> Block {
        var block = Block(command)
        block.u16(fork)
        return block
    }

    public static func read(fork: UInt16, offset: Int32, count: Int32) -> [UInt8] {
        var block = forkCommand(0x1B, fork)
        block.i32(offset)
        block.i32(count)
        block.raw([0, 0])  // no newline mask
        return block.bytes
    }

    public static func write(fork: UInt16, offset: Int32, count: Int32) -> [UInt8] {
        var block = forkCommand(0x21, fork)
        block.i32(offset)
        block.i32(count)
        return block.bytes
    }

    public static func setForkLength(fork: UInt16, resource: Bool, length: Int32) -> [UInt8] {
        var block = forkCommand(0x1F, fork)
        block.u16(forkLengthBit(resource: resource))
        block.i32(length)
        return block.bytes
    }

    public static func flushFork(_ fork: UInt16) -> [UInt8] { forkCommand(0x0B, fork).bytes }

    public static func closeFork(_ fork: UInt16) -> [UInt8] { forkCommand(0x04, fork).bytes }

    private static func named(_ command: UInt8, volume: UInt16, directory: UInt32, name: [UInt8]) -> Block {
        var block = at(command, volume: volume, directory: directory)
        block.path(name)
        return block
    }

    /// FPCreateFile, soft create (an existing file is ObjectExists).
    public static func createFile(volume: UInt16, directory: UInt32, name: [UInt8]) -> [UInt8] {
        named(0x07, volume: volume, directory: directory, name: name).bytes
    }

    public static func createDirectory(volume: UInt16, directory: UInt32, name: [UInt8]) -> [UInt8] {
        named(0x06, volume: volume, directory: directory, name: name).bytes
    }

    public static func delete(volume: UInt16, directory: UInt32, name: [UInt8]) -> [UInt8] {
        named(0x08, volume: volume, directory: directory, name: name).bytes
    }

    public static func rename(volume: UInt16, directory: UInt32, name: [UInt8], newName: [UInt8]) -> [UInt8] {
        var block = named(0x1C, volume: volume, directory: directory, name: name)
        block.path(newName)
        return block.bytes
    }

    /// FPMoveAndRename into the directory `destination` itself; an empty
    /// new name keeps the object's name.
    public static func moveAndRename(
        volume: UInt16, source: UInt32, name: [UInt8], destination: UInt32, newName: [UInt8]
    ) -> [UInt8] {
        var block = at(0x17, volume: volume, directory: source)
        block.u32(destination)
        block.path(name)
        block.path([])
        block.path(newName)
        return block.bytes
    }

    /// FPSetFileDirParms: the parameters that `bitmap` names (a subset of
    /// `settableBitmap`), after a pad to an even offset, in bitmap order.
    public static func setFileDirParams(
        volume: UInt16, directory: UInt32, name: [UInt8], bitmap: UInt16, attributes: UInt16,
        created: Int32, modified: Int32, backup: Int32, finderInfo: [UInt8]
    ) -> [UInt8] {
        var block = at(0x23, volume: volume, directory: directory)
        block.u16(bitmap)
        block.path(name)
        block.alignEven()
        if bitmap & 0x0001 != 0 { block.u16(attributes) }
        if bitmap & 0x0004 != 0 { block.i32(created) }
        if bitmap & 0x0008 != 0 { block.i32(modified) }
        if bitmap & 0x0010 != 0 { block.i32(backup) }
        if bitmap & 0x0020 != 0 {
            var info = Array(finderInfo.prefix(32))
            while info.count < 32 { info.append(0) }
            block.raw(info)
        }
        return block.bytes
    }

    /// Encode an `FPGetSrvrMsg` (`afpGetSrvrMsg`, command `0x26`) 6-byte request block.
    ///
    /// Spec: *AFP Version 2.1* pp. 13–14 (`type = 0` login greeting, `type = 1` server/shutdown
    /// message; `bitmap = 0x0001` MacRoman `Str199`, or `0x0003` UTF-8 on AFP 3.0+).
    public static func getServerMessage(type: UInt16 = 1, bitmap: UInt16 = 1) -> [UInt8] {
        // Block(0x26) writes [0x26, 0x00] (CommandCode + Pad), followed by MessageType & MessageBitmap (BE16)
        var block = Block(0x26)
        block.u16(type)
        block.u16(bitmap)
        return block.bytes
    }

    // MARK: - Parsers

    private struct Cursor {
        let bytes: [UInt8]
        var at: Int
        let end: Int

        init(_ bytes: [UInt8], from start: Int, to end: Int) {
            self.bytes = bytes
            self.at = start
            self.end = end
        }

        mutating func u8() throws -> UInt8 {
            guard at < end else { throw AFPWire.paramErr }
            defer { at += 1 }
            return bytes[at]
        }

        mutating func u16() throws -> UInt16 { UInt16(try u8()) << 8 | UInt16(try u8()) }
        mutating func u32() throws -> UInt32 { UInt32(try u16()) << 16 | UInt32(try u16()) }
        mutating func i32() throws -> Int32 { Int32(bitPattern: try u32()) }

        mutating func take(_ count: Int) throws -> [UInt8] {
            guard count >= 0, end - at >= count else { throw AFPWire.paramErr }
            defer { at += count }
            return Array(bytes[at..<(at + count)])
        }
    }

    /// The server time FPGetSrvrParms returns (raw AFP date).
    public static func parseServerTime(_ reply: [UInt8]) throws -> Int32 {
        var cursor = Cursor(reply, from: 0, to: reply.count)
        return try cursor.i32()
    }

    public static func parseOpenVolume(_ reply: [UInt8]) throws -> AFPOpenedVolume {
        var c = Cursor(reply, from: 0, to: reply.count)
        guard try c.u16() == openVolumeBitmap else { throw paramErr }
        let attributes = try c.u16()
        let signature = try c.u16()
        let created = try c.i32(), modified = try c.i32(), backup = try c.i32()
        let volumeID = try c.u16()
        let free = try c.u32(), total = try c.u32()
        return AFPOpenedVolume(
            volumeID: volumeID, attributes: attributes, signature: signature, created: created,
            modified: modified, backup: backup, bytesFree: free, bytesTotal: total
        )
    }

    /// The parameters of one entry in `bytes[start..<end]` (name offsets are
    /// relative to `start`), in bitmap order.
    static func parseParameters(
        _ bytes: [UInt8], start: Int, end: Int, isDirectory: Bool, bitmap: UInt16
    ) throws -> AFPEntry {
        var c = Cursor(bytes, from: start, to: end)
        var entry = AFPEntry()
        entry.isDirectory = isDirectory
        func has(_ bit: Int) -> Bool { bitmap & (1 << bit) != 0 }
        if has(0) { entry.attributes = try c.u16() }
        if has(1) { entry.parentID = try c.u32() }
        if has(2) { entry.created = try c.i32() }
        if has(3) { entry.modified = try c.i32() }
        if has(4) { entry.backup = try c.i32() }
        if has(5) { entry.finderInfo = try c.take(32) }
        let longNameOffset: UInt16 = try has(6) ? c.u16() : 0
        if has(7) { _ = try c.u16() }
        if has(8) { entry.nodeID = try c.u32() }
        if isDirectory {
            if has(9) { entry.offspring = try c.u16() }
            if has(10) { entry.ownerID = try c.u32() }
            if has(11) { entry.groupID = try c.u32() }
            if has(12) { entry.accessRights = try c.u32() }
        } else {
            if has(9) { entry.dataLength = try c.u32() }
            if has(10) { entry.resourceLength = try c.u32() }
        }
        if has(6) {
            // The offset may not point back into the fixed parameters' start
            // (0) or past the entry.
            let offset = Int(longNameOffset)
            guard offset > 0, offset < end - start else { throw paramErr }
            var name = Cursor(bytes, from: start + offset, to: end)
            let length = Int(try name.u8())
            entry.name = try name.take(length)
        }
        return entry
    }

    /// An FPEnumerate reply: the bitmaps (which must be the ones asked
    /// for), the count and that many structures. A structure is a length
    /// byte (counting itself, at least 2), the flag byte (bit 7 directory)
    /// and the parameters. A reply holding fewer structures than its count
    /// ends there; a structure that does not fit, or is malformed, is
    /// ParamErr.
    public static func parseEnumerate(_ reply: [UInt8]) throws -> [AFPEntry] {
        var c = Cursor(reply, from: 0, to: reply.count)
        guard try c.u16() == fileBitmap, try c.u16() == directoryBitmap else { throw paramErr }
        let count = Int(try c.u16())
        var entries: [AFPEntry] = []
        var at = c.at
        for _ in 0..<count {
            guard at < reply.count else { break }
            let length = Int(reply[at])
            guard length >= 2, reply.count - at >= length else { throw paramErr }
            let isDirectory = reply[at + 1] & 0x80 != 0
            entries.append(try parseParameters(
                reply, start: at + 2, end: at + length, isDirectory: isDirectory,
                bitmap: isDirectory ? directoryBitmap : fileBitmap
            ))
            at += length
        }
        return entries
    }

    /// An FPGetFileDirParms reply: the file and directory bitmaps (the one
    /// that does not apply is 0), the flag byte, a pad, the parameters.
    public static func parseFileDirParams(_ reply: [UInt8]) throws -> AFPEntry {
        var c = Cursor(reply, from: 0, to: reply.count)
        let returnedFile = try c.u16(), returnedDirectory = try c.u16()
        let isDirectory = try c.u8() & 0x80 != 0
        _ = try c.u8()
        if isDirectory {
            guard returnedDirectory == directoryBitmap else { throw paramErr }
        } else {
            guard returnedFile == fileBitmap else { throw paramErr }
        }
        return try parseParameters(
            reply, start: c.at, end: reply.count, isDirectory: isDirectory,
            bitmap: isDirectory ? directoryBitmap : fileBitmap
        )
    }

    /// An FPOpenFork reply for `openFork`: the bitmap, the fork reference,
    /// the opened fork's length.
    public static func parseOpenFork(_ reply: [UInt8], resource: Bool) throws -> (fork: UInt16, length: UInt32) {
        var c = Cursor(reply, from: 0, to: reply.count)
        guard try c.u16() == forkLengthBit(resource: resource) else { throw paramErr }
        let fork = try c.u16()
        return (fork, try c.u32())
    }

    /// FPCreateDir's reply: the new directory's ID.
    public static func parseDirectoryID(_ reply: [UInt8]) throws -> UInt32 {
        var c = Cursor(reply, from: 0, to: reply.count)
        return try c.u32()
    }

    /// FPWrite's reply: the offset just past the last byte written.
    public static func parseWriteEnd(_ reply: [UInt8]) throws -> Int32 {
        var c = Cursor(reply, from: 0, to: reply.count)
        return try c.i32()
    }

    /// Parse an `FPGetSrvrMsg` (`0x26`) reply into raw encoded message bytes.
    ///
    /// Spec: *AFP Version 2.1* p. 14 & *AFP Reference* (AFP 3.0+ `kUTF8SrvrMsg`):
    /// skips `MessageType` (offset 0..1), checks `MessageBitmap` (offset 2..3) bit 0 (`0x0001`),
    /// and reads a 2-byte BE length if bit 1 (`0x0002`, UTF-8) is set or a 1-byte Pascal length otherwise.
    public static func parseServerMessage(_ reply: [UInt8]) throws -> [UInt8] {
        var c = Cursor(reply, from: 0, to: reply.count)
        _ = try c.u16() // MessageType (0 = login, 1 = server)
        let bitmap = try c.u16()
        // Bit 0 (0x0001) indicates whether a message string follows
        guard bitmap & 0x0001 != 0 else { return [] }
        // Bit 1 (0x0002, AFP 3.0+) selects 2-byte big-endian UTF-8 length vs 1-byte MacRoman Pascal length
        let length: Int = (bitmap & 0x0002 != 0) ? Int(try c.u16()) : Int(try c.u8())
        return try c.take(length)
    }

    /// Parse an `FPGetSrvrMsg` (`0x26`) reply into a decoded `AFPServerMessageReply`
    /// (MacRoman or UTF-8 with CR line endings normalized to LF).
    public static func parseServerMessageReply(_ reply: [UInt8]) throws -> AFPServerMessageReply {
        try AFPCommandBuilder.parseServerMessage(data: Data(reply))
    }

    /// The Randnum challenge FPLogin answers with AuthContinue: the ID and
    /// the 8-byte random number.
    public static func parseChallenge(_ payload: [UInt8]) throws -> (id: UInt16, random: [UInt8]) {
        var c = Cursor(payload, from: 0, to: payload.count)
        let id = try c.u16()
        return (id, try c.take(8))
    }
}

extension Array where Element == UInt8 {
    /// Overwrite every byte with 0 (key material, passwords) before the
    /// array is dropped. Best effort: copies already made elsewhere remain.
    public mutating func zeroFill() {
        for index in indices { self[index] = 0 }
    }
}

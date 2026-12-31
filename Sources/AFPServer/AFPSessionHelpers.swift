// AFPSessionHelpers.swift
// AFPServer
//
// Pure parsing, pathname validation, concurrency gate, and login throttle
// helpers shared across AFPSessionHandler extensions.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AppleTalkCore
import Utilities

/// Claimed once, from any task.
final class OnceGate: @unchecked Sendable {
    private let lock = PlatformLock()
    private var claimed = false
    func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
}

/// Reads a request block; every read past the end is ParamErr.
struct AFPRequestReader {
    let bytes: [UInt8]
    var offset: Int

    init(_ payload: Data, at offset: Int = 0) {
        self.bytes = [UInt8](payload)
        self.offset = offset
    }

    var remaining: Int { bytes.count - offset }

    mutating func u8() throws -> UInt8 {
        guard remaining >= 1 else { throw AFPVolumeError(.paramErr) }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func u16() throws -> UInt16 { UInt16(try u8()) << 8 | UInt16(try u8()) }
    mutating func u32() throws -> UInt32 { UInt32(try u16()) << 16 | UInt32(try u16()) }
    mutating func u64() throws -> UInt64 { UInt64(try u32()) << 32 | UInt64(try u32()) }
    mutating func i64() throws -> Int64 { Int64(bitPattern: try u64()) }

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw AFPVolumeError(.paramErr) }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    mutating func pascal() throws -> [UInt8] { try take(Int(try u8())) }

    /// A Pascal string decoded as UTF-8 on AFP 3.0+ or in `encoding` (MacRoman / Shift-JIS) on AFP 1.1–2.x.
    mutating func string(utf8: Bool = false, encoding: MacScriptEncoding = .macRoman) throws -> String {
        let raw = try pascal()
        if utf8 {
            return String(decoding: raw, as: UTF8.self)
        }
        return encoding.decodeLossy(raw)
    }

    /// Typed name as used in `FPLoginExt` (`0x3F`) `UserName` / `PathName`:
    /// - Type `3` (`kFPUTF8Name`): `UInt16 BE length + UTF-8 bytes` (NO 4-byte TextEncodingHint).
    /// - Type `1` / `2` (legacy): `UInt8 length + MacRoman bytes`.
    mutating func typedLoginName() throws -> (type: UInt8, bytes: [UInt8]) {
        let type = try u8()
        switch type {
        case 3:
            let len = Int(try u16())
            return (type, try take(len))
        case 1, 2:
            return (type, try pascal())
        default:
            throw AFPVolumeError(.paramErr, "bad typed login name type")
        }
    }

    /// PathType + Pathname, validated (`AFPPathname`).
    ///
    /// Supports:
    /// - Type `1` (`kFPShortName`): 1-byte length + `encoding` (max 12B per component)
    /// - Type `2` (`kFPLongName`): 1-byte length + `encoding` (max 31B per component)
    /// - Type `3` (`kFPUTF8Name`, AFP 3.0+ when `allowUTF8 == true`):
    ///   4-byte `TextEncodingHint` + 2-byte big-endian `Length` + UTF-8 bytes
    ///   (*Apple Filing Protocol Reference*, "Pathname" / "AFPName").
    mutating func pathname(
        allowUTF8: Bool = false,
        encoding: MacScriptEncoding = .macRoman,
        normalization: AFPUnicodeNormalization = .nfc
    ) throws -> AFPPathname {
        let type = try u8()
        if type == 3 {
            guard allowUTF8 else { throw AFPVolumeError(.paramErr, "UTF-8 path requires AFP 3.x") }
            _ = try u32() // 4-byte TextEncodingHint (e.g. 0x08000103)
            let len = Int(try u16())
            return try AFPPathname(type: 3, bytes: try take(len), encoding: encoding, normalization: normalization)
        }
        return try AFPPathname(type: type, bytes: try pascal(), encoding: encoding, normalization: normalization)
    }

    /// PathType + a single name (`FPRename`, `FPMoveAndRename`, `FPCopyFile`): nil when empty.
    mutating func newName(
        allowUTF8: Bool = false,
        encoding: MacScriptEncoding = .macRoman,
        normalization: AFPUnicodeNormalization = .nfc
    ) throws -> String? {
        let type = try u8()
        if type == 3 {
            guard allowUTF8 else { throw AFPVolumeError(.paramErr, "UTF-8 new name requires AFP 3.x") }
            _ = try u32() // 4-byte TextEncodingHint
            let len = Int(try u16())
            let raw = try take(len)
            if raw.isEmpty { return nil }
            return try AFPPathname.validatedUTF8Name(raw, normalization: normalization)
        }
        guard type == 1 || type == 2 else { throw AFPVolumeError(.paramErr, "bad path type") }
        let raw = try pascal()
        if raw.isEmpty { return nil }
        return try AFPPathname.validatedName(raw, limit: AFPPathname.limit(forType: type), encoding: encoding)
    }

    /// Skip a pad byte that makes the next field start at an even offset
    /// of the request block.
    mutating func alignEven() {
        if offset % 2 != 0, offset < bytes.count { offset += 1 }
    }
}

/// A pathname as AFP sends it (Inside AppleTalk 13-17): elements
/// separated by single null bytes; each further consecutive null ascends one
/// level. Every element is validated here, the one place names enter the
/// server, by AFP's own rules for a name (Inside AppleTalk 13-11): 1-31
/// bytes (12 for short names), no null ($00) and no colon ($3A, HFS's
/// separator). Everything else is an ordinary name character: `/` is one
/// on a Mac (a volume backed by a POSIX directory maps it at its own
/// boundary), and `.` and `..` are names like any other, not syntax: the
/// only "parent" in AFP is a further null. Ascent is resolved by directory
/// ID (`AFPSessionHandler.resolve`), never written into a path, and a
/// volume is only ever handed one such element.
struct AFPPathname: Equatable {
    enum Step: Equatable {
        case up
        case name(String)
    }

    var steps: [Step]

    /// Whether, starting at the volume root (or its parent), the pathname
    /// ascends past the root: refused before any volume is asked.
    func ascendsPastRoot(from directoryID: UInt32) -> Bool {
        guard directoryID == 1 || directoryID == 2 else { return false }
        var depth = directoryID == 1 ? -1 : 0
        for step in steps {
            switch step {
            case .up: depth -= 1
            case .name: depth += 1
            }
            if depth < 0 && !(directoryID == 1 && depth == -1 && step == steps.first) { return true }
        }
        return false
    }

    static func limit(forType type: UInt8) -> Int {
        switch type {
        case 1: return 12
        case 2: return 31
        default: return 1024
        }
    }

    init(steps: [Step]) { self.steps = steps }

    init(
        type: UInt8,
        bytes: [UInt8],
        encoding: MacScriptEncoding = .macRoman,
        normalization: AFPUnicodeNormalization = .nfc
    ) throws {
        guard type == 1 || type == 2 || type == 3 else { throw AFPVolumeError(.paramErr, "bad path type") }
        let limit = Self.limit(forType: type)
        var tokens = bytes.split(separator: 0, omittingEmptySubsequences: false).map(Array.init)
        // A leading or trailing single null is only a separator.
        if tokens.first?.isEmpty == true { tokens.removeFirst() }
        if tokens.last?.isEmpty == true { tokens.removeLast() }
        if type == 3 {
            steps = try tokens.map {
                $0.isEmpty ? .up : .name(try Self.validatedUTF8Name($0, normalization: normalization))
            }
        } else {
            steps = try tokens.map {
                $0.isEmpty ? .up : .name(try Self.validatedName($0, limit: limit, encoding: encoding))
            }
        }
    }

    static func validatedName(_ raw: [UInt8], limit: Int, encoding: MacScriptEncoding = .macRoman) throws -> String {
        // Neither 0x00 (NUL) nor 0x3A (':') can appear as a lead or trail byte in MacRoman or
        // Shift-JIS (Shift-JIS trail bytes are 0x40..0x7E / 0x80..0xFC).
        guard !raw.isEmpty, raw.count <= limit, !raw.contains(0), !raw.contains(0x3A) else {
            throw AFPVolumeError(.paramErr, "bad name")
        }
        return encoding.decodeLossy(raw)
    }

    /// Validate and normalize an AFP 3.0+ UTF-8 component (`kFPUTF8Name`, type 3) using the
    /// configured Unicode normalization policy (`.nfc`, `.nfd`, or `.preserve`).
    ///
    /// Rejects empty names, NUL (`0x00`), HFS colon (`0x3A`), invalid UTF-8 sequences,
    /// and components exceeding 1024 bytes.
    static func validatedUTF8Name(
        _ raw: [UInt8],
        normalization: AFPUnicodeNormalization = .nfc
    ) throws -> String {
        guard !raw.isEmpty, raw.count <= 1024, !raw.contains(0), !raw.contains(0x3A) else {
            throw AFPVolumeError(.paramErr, "bad UTF-8 name")
        }
        guard let decoded = String(bytes: raw, encoding: .utf8) else {
            throw AFPVolumeError(.paramErr, "invalid UTF-8")
        }
        return normalization.normalize(decoded)
    }

    /// Encode a filename to AFP 3.0+ wire UTF-8 (NFD canonical decomposition unless
    /// `normalization == .preserve`, matching Apple `AppleFileServer` & Netatalk `UTF8-MAC`
    /// expectations for Mac OS X 10.0–10.6 on both native and WASI targets).
    static func wireUTF8Bytes(
        for name: String,
        normalization: AFPUnicodeNormalization = .nfc
    ) -> [UInt8] {
        if normalization == .preserve {
            return Array(name.utf8)
        }
        return Array(UnicodeCanonicalNormalizer.toNFD(name).utf8)
    }
}

/// Failed logins per client endpoint (AppleTalk `(net, node)` or TCP/DSI IP address),
/// shared by every session of a server: a station that keeps guessing passwords is locked
/// out for a while without affecting other TCP/AppleTalk clients.
final class AFPLoginThrottle: @unchecked Sendable {
    static let maxFailuresPerClient = 10
    static let window: Duration = .seconds(300)
    private let lock = PlatformLock()
    private var failures: [String: (count: Int, since: ContinuousClock.Instant)] = [:]

    static func key(for address: AppleTalkAddress?) -> String {
        guard let address else { return "at:0.0" }
        return "at:\(address.network).\(address.node)"
    }

    func isLockedOut(_ clientKey: String) -> Bool {
        lock.withLock {
            guard let entry = failures[clientKey] else { return false }
            if ContinuousClock.now - entry.since > Self.window {
                failures[clientKey] = nil
                return false
            }
            return entry.count >= Self.maxFailuresPerClient
        }
    }

    func failed(_ clientKey: String) {
        lock.withLock {
            if let entry = failures[clientKey], ContinuousClock.now - entry.since <= Self.window {
                failures[clientKey] = (entry.count + 1, entry.since)
            } else {
                if failures.count >= 4096 { failures.removeAll() }
                failures[clientKey] = (1, .now)
            }
        }
    }

    /// Convenience overload for AppleTalk addresses.
    func isLockedOut(_ address: AppleTalkAddress?) -> Bool {
        isLockedOut(Self.key(for: address))
    }

    /// Convenience overload for AppleTalk addresses.
    func failed(_ address: AppleTalkAddress?) {
        failed(Self.key(for: address))
    }
}

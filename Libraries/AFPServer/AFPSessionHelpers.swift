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
    private let lock = ServerLock()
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

    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remaining >= count else { throw AFPVolumeError(.paramErr) }
        defer { offset += count }
        return Array(bytes[offset..<offset + count])
    }

    mutating func pascal() throws -> [UInt8] { try take(Int(try u8())) }

    /// A Pascal string in MacRoman.
    mutating func string() throws -> String {
        let raw = try pascal()
        return MacRomanCodec.decode(raw) ?? String(decoding: raw, as: UTF8.self)
    }

    /// PathType + Pathname, validated (`AFPPathname`).
    mutating func pathname() throws -> AFPPathname {
        let type = try u8()
        return try AFPPathname(type: type, bytes: try pascal())
    }

    /// PathType + a single name (FPRename's, FPMoveAndRename's and
    /// FPCopyFile's new name): nil when empty.
    mutating func newName() throws -> String? {
        let type = try u8()
        guard type == 1 || type == 2 else { throw AFPVolumeError(.paramErr, "bad path type") }
        let raw = try pascal()
        if raw.isEmpty { return nil }
        return try AFPPathname.validatedName(raw, limit: AFPPathname.limit(forType: type))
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

    static func limit(forType type: UInt8) -> Int { type == 1 ? 12 : 31 }

    init(steps: [Step]) { self.steps = steps }

    init(type: UInt8, bytes: [UInt8]) throws {
        guard type == 1 || type == 2 else { throw AFPVolumeError(.paramErr, "bad path type") }
        let limit = Self.limit(forType: type)
        var tokens = bytes.split(separator: 0, omittingEmptySubsequences: false).map(Array.init)
        // A leading or trailing single null is only a separator.
        if tokens.first?.isEmpty == true { tokens.removeFirst() }
        if tokens.last?.isEmpty == true { tokens.removeLast() }
        steps = try tokens.map { $0.isEmpty ? .up : .name(try Self.validatedName($0, limit: limit)) }
    }

    static func validatedName(_ raw: [UInt8], limit: Int) throws -> String {
        guard !raw.isEmpty, raw.count <= limit, !raw.contains(0), !raw.contains(0x3A) else {
            throw AFPVolumeError(.paramErr, "bad name")
        }
        return MacRomanCodec.decode(raw) ?? String(decoding: raw, as: UTF8.self)
    }
}

/// Failed logins per client endpoint (AppleTalk `(net, node)` or TCP/DSI IP address),
/// shared by every session of a server: a station that keeps guessing passwords is locked
/// out for a while without affecting other TCP/AppleTalk clients.
final class AFPLoginThrottle: @unchecked Sendable {
    static let maxFailuresPerClient = 10
    static let window: Duration = .seconds(300)
    private let lock = ServerLock()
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

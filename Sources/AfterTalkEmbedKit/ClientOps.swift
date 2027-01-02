// ClientOps.swift
// AfterTalkEmbedKit
//
// The client ops a host browses a server's volumes with (0x2F-0x3F):
// login with any UAM, volumes opened by reference, directory IDs, ranged
// fork reads and writes. Each request becomes one or a bounded series of
// AFP commands (AFPWire); nothing read from the host or the wire is
// trusted to fit an integer, a loop count or a buffer without a check.
//
// Passwords pass through verbatim and are never logged, put in an event or
// an error message; the buffers holding them are zeroed after use (best
// effort: the transport's own copies are released, not overwritten).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AFPSession
import Utilities

/// Carries out the requests with which a host program browses and changes a server's volumes.
enum EmbedClientOps {
    /// The most bytes one `clientForkRead`/`clientForkWrite` moves.
    static let maxTransfer = 1 << 20
    /// The longest password a request may carry (AFP sends 8 bytes).
    static let maxPassword = 8
    /// Volume names: a Pascal string of at most 27 bytes (AFP 2.x).
    static let maxVolumeName = 27

    static var paramErr: AFPError { AFPError.afpError(code: AFPResultCode.paramErr.rawValue) }

    static func handles(_ op: EmbedOp) -> Bool {
        (EmbedOp.clientLogin.rawValue...EmbedOp.clientCloseVolume.rawValue).contains(op.rawValue)
    }

    static func perform(_ op: EmbedOp, _ input: RecordReader, on session: AFPSession) async throws -> [UInt8] {
        var input = input
        var output = RecordWriter()
        let afp = await session.afpClient
        switch op {
        case .clientLogin:
            guard let method = AFPLoginMethod(rawValue: try input.u8()) else { throw paramErr }
            let userName = try input.string()
            var password = try passwordBytes(&input)
            defer { password.zeroFill() }
            // Guest sends neither; the others send the user name as a
            // Pascal string (MacRoman, at most 255 bytes).
            let user: [UInt8] = try method == .guest ? [] : AFPWire.name(userName, minimum: 0, limit: 255)
            try await session.login(method: method, user: user, password: method == .guest ? [] : password)

        case .clientOpenVolumeRef:
            let name = try AFPWire.name(try input.string(), limit: maxVolumeName)
            var password = try passwordBytes(&input)
            defer { password.zeroFill() }
            // Server time first: a failure then leaves nothing open.
            let serverTime = try AFPWire.parseServerTime(try await afp.command(AFPWire.getServerParams()))
            var block = AFPWire.openVolume(name: name, password: password.isEmpty ? nil : password)
            defer { block.zeroFill() }
            let volume = try AFPWire.parseOpenVolume(try await afp.command(block))
            output.u16(volume.volumeID)
            output.u16(volume.attributes)
            output.u16(volume.signature)
            output.i32(volume.created)
            output.i32(volume.modified)
            output.i32(volume.backup)
            output.u32(volume.bytesFree)
            output.u32(volume.bytesTotal)
            output.i32(serverTime)

        case .clientEnumerate:
            let (volume, directory, name) = try target(&input, emptyName: true)
            let start = try input.u16()
            let count = try input.u16()
            let asked = try input.u16()
            guard start >= 1 else { throw paramErr }
            let maxReply = asked == 0 ? UInt16(AFPWire.quantum) : min(asked, UInt16(AFPWire.quantum))
            let reply = try await afp.command(AFPWire.enumerate(
                volume: volume, directory: directory, name: name, startIndex: start, count: count, maxReply: maxReply
            ))
            let entries = try AFPWire.parseEnumerate(reply)
            // Never more than asked for, whatever the server sent.
            let kept = entries.prefix(Int(count))
            output.u16(UInt16(clamping: kept.count))
            for entry in kept { write(entry, into: &output) }

        case .clientGetInfo:
            let (volume, directory, name) = try target(&input, emptyName: true)
            let reply = try await afp.command(AFPWire.getFileDirParams(volume: volume, directory: directory, name: name))
            write(try AFPWire.parseFileDirParams(reply), into: &output)

        case .clientForkOpen:
            let (volume, directory, name) = try target(&input, emptyName: false)
            let resource = try input.u8() & 0x01 != 0
            let mode = try input.u16()
            let reply = try await afp.command(AFPWire.openFork(
                volume: volume, directory: directory, name: name, resource: resource, accessMode: mode
            ))
            let opened = try AFPWire.parseOpenFork(reply, resource: resource)
            output.u16(opened.fork)
            output.u32(opened.length)

        case .clientForkRead:
            let fork = try input.u16()
            let offset = try input.u32()
            let length = try input.u32()
            let start = try range(offset: offset, length: length)
            output.bytes(try await read(fork: fork, offset: start, length: Int(length), on: afp))

        case .clientForkWrite:
            let fork = try input.u16()
            let offset = try input.u32()
            let data = input.rest()
            guard let length = UInt32(exactly: data.count) else { throw paramErr }
            let start = try range(offset: offset, length: length)
            output.u32(UInt32(bitPattern: try await write(fork: fork, offset: start, data: data, on: afp)))

        case .clientForkSetLength:
            let fork = try input.u16()
            guard let length = Int32(exactly: try input.u32()) else { throw paramErr }
            do {
                _ = try await afp.command(AFPWire.setForkLength(fork: fork, resource: false, length: length))
            } catch AFPError.afpError(let code, _) where code == AFPResultCode.bitmapErr.rawValue {
                // The data fork's length bit is wrong for a resource fork on
                // a server that checks: name the resource fork's instead.
                _ = try await afp.command(AFPWire.setForkLength(fork: fork, resource: true, length: length))
            }

        case .clientForkFlush:
            _ = try await afp.command(AFPWire.flushFork(try input.u16()))

        case .clientCreateFile:
            let (volume, directory, name) = try target(&input, emptyName: false)
            _ = try await afp.command(AFPWire.createFile(volume: volume, directory: directory, name: name))

        case .clientCreateDir:
            let (volume, directory, name) = try target(&input, emptyName: false)
            let reply = try await afp.command(AFPWire.createDirectory(volume: volume, directory: directory, name: name))
            output.u32(try AFPWire.parseDirectoryID(reply))

        case .clientDeleteItem:
            let (volume, directory, name) = try target(&input, emptyName: true)
            _ = try await afp.command(AFPWire.delete(volume: volume, directory: directory, name: name))

        case .clientRenameItem:
            let (volume, directory, name) = try target(&input, emptyName: true)
            let newName = try AFPWire.name(try input.string())
            _ = try await afp.command(AFPWire.rename(volume: volume, directory: directory, name: name, newName: newName))

        case .clientMove:
            let (volume, source, name) = try target(&input, emptyName: true)
            let destination = try input.u32()
            let newName = try AFPWire.name(try input.string(), minimum: 0)
            _ = try await afp.command(AFPWire.moveAndRename(
                volume: volume, source: source, name: name, destination: destination, newName: newName
            ))

        case .clientSetInfo:
            let (volume, directory, name) = try target(&input, emptyName: true)
            let bitmap = try input.u16()
            let attributes = try input.u16()
            let created = try input.i32(), modified = try input.i32(), backup = try input.i32()
            var finderInfo: [UInt8] = []
            for _ in 0..<32 { finderInfo.append(try input.u8()) }
            guard bitmap != 0, bitmap & ~AFPWire.settableBitmap == 0 else { throw paramErr }
            _ = try await afp.command(AFPWire.setFileDirParams(
                volume: volume, directory: directory, name: name, bitmap: bitmap, attributes: attributes,
                created: created, modified: modified, backup: backup, finderInfo: finderInfo
            ))

        case .clientGetServerMessage:
            let message = try AFPWire.parseServerMessage(try await afp.command(AFPWire.getServerMessage()))
            output.string(MacRomanCodec.decode(message) ?? "")

        case .clientCloseVolume:
            _ = try await afp.command(AFPWire.closeVolume(try input.u16()))

        default:
            throw EmbedFailure(status: .unknownOp, message: "op \(op) is not a client op")
        }
        return output.buffer
    }

    // MARK: - Inputs

    /// u8 n + n bytes, n ≤ 8.
    private static func passwordBytes(_ input: inout RecordReader) throws -> [UInt8] {
        let count = Int(try input.u8())
        guard count <= maxPassword else { throw paramErr }
        var bytes: [UInt8] = []
        for _ in 0..<count { bytes.append(try input.u8()) }
        return bytes
    }

    /// u16 volume, u32 directory ID, str name (empty allowed where the
    /// directory itself is meant).
    private static func target(_ input: inout RecordReader, emptyName: Bool) throws -> (UInt16, UInt32, [UInt8]) {
        let volume = try input.u16()
        let directory = try input.u32()
        let name = try AFPWire.name(try input.string(), minimum: emptyName ? 0 : 1)
        return (volume, directory, name)
    }

    /// A transfer's start: at most `maxTransfer` bytes, ending at or before
    /// Int32.max (AFP 2.x fork offsets are signed 32-bit).
    private static func range(offset: UInt32, length: UInt32) throws -> Int32 {
        guard length <= maxTransfer, UInt64(offset) + UInt64(length) <= UInt64(Int32.max),
              let start = Int32(exactly: offset) else { throw paramErr }
        return start
    }

    // MARK: - Forks

    /// FPReads of at most one quantum until `length` bytes, the end of the
    /// fork (EOF with or without data) or a read that returns nothing. A
    /// reply longer than asked for is cut. Starting at or past the end
    /// returns no bytes, successfully.
    /// `clientRead`: the data fork of `path` (relative to the open volume's
    /// current directory, `/`-separated), read in ranges with a running
    /// total; more than `limit` bytes fails with -4 the moment the total
    /// passes it, whatever size the server reported. The resource fork is
    /// never opened.
    static func readWholeDataFork(_ path: String, limit: Int, on session: AFPSession) async throws -> [UInt8] {
        guard let volume = await session.currentVolumeID else {
            throw EmbedFailure(status: .badState, message: "no volume open")
        }
        let directory = await session.directoryID
        var name: [UInt8] = []
        for (index, part) in path.split(separator: "/").enumerated() {
            guard let bytes = MacRomanCodec.encode(String(part)), !bytes.isEmpty, bytes.count <= 31, !bytes.contains(0) else {
                throw paramErr
            }
            if index > 0 { name.append(0) }
            name.append(contentsOf: bytes)
        }
        guard !name.isEmpty, name.count <= 255 else { throw paramErr }
        let afp = await session.afpClient
        let reply = try await afp.command(AFPWire.openFork(volume: volume, directory: directory, name: name, resource: false, accessMode: 0x0001))
        let fork = try AFPWire.parseOpenFork(reply, resource: false).fork
        let result: Result<[UInt8], any Error>
        do {
            let data = try await read(fork: fork, offset: 0, length: limit + 1, on: afp)
            result = data.count > limit
                ? .failure(EmbedFailure(status: .failed, message: "the data fork is larger than 16 MiB: use clientForkRead"))
                : .success(data)
        } catch {
            result = .failure(error)
        }
        _ = try? await afp.command(AFPWire.closeFork(fork))
        return try result.get()
    }

    private static func read(fork: UInt16, offset: Int32, length: Int, on afp: AFPClient) async throws -> [UInt8] {
        var data: [UInt8] = []
        var position = offset
        var remaining = length
        while remaining > 0 {
            let asked = min(remaining, AFPWire.quantum)
            let chunk: [UInt8]
            var atEnd = false
            do {
                chunk = try await afp.command(AFPWire.read(fork: fork, offset: position, count: Int32(asked)))
            } catch AFPError.afpError(let code, let payload) where code == AFPResultCode.eofErr.rawValue {
                chunk = [UInt8](payload)
                atEnd = true
            }
            let taken = chunk.prefix(asked)
            data.append(contentsOf: taken)
            remaining -= taken.count
            position += Int32(taken.count)  // ≤ asked: stays within the checked range
            if atEnd || taken.isEmpty { break }
        }
        return data
    }

    /// FPWrites of at most one quantum. The server may write fewer bytes
    /// than sent; each write continues from the offset it returns, which
    /// must move forward and stay inside what was sent.
    private static func write(fork: UInt16, offset: Int32, data: [UInt8], on afp: AFPClient) async throws -> Int32 {
        var position = offset
        var done = 0
        while done < data.count {
            let count = min(data.count - done, AFPWire.quantum)
            let chunk = Array(data[done..<(done + count)])
            let reply = try await afp.writeCommand(
                AFPWire.write(fork: fork, offset: position, count: Int32(count)), data: chunk
            )
            let end = try AFPWire.parseWriteEnd(reply)
            let written = Int64(end) - Int64(position)
            guard written > 0, written <= Int64(count) else {
                throw EmbedFailure(status: .failed, message: "FPWrite returned end offset \(end) for \(count) bytes at \(position)")
            }
            done += Int(written)
            position = end
        }
        return position
    }

    // MARK: - Output

    /// Entry: u32 node ID, u32 parent ID, u8 flags (bit 0 directory), u16
    /// attributes, i32 created, i32 modified, i32 backup, 32 bytes Finder
    /// info, u32 data fork length, u32 resource fork length, u16 offspring
    /// count, u32 owner ID, u32 group ID, u32 access rights, str name.
    static func write(_ entry: AFPEntry, into output: inout RecordWriter) {
        output.u32(entry.nodeID)
        output.u32(entry.parentID)
        output.u8(entry.isDirectory ? 1 : 0)
        output.u16(entry.attributes)
        output.i32(entry.created)
        output.i32(entry.modified)
        output.i32(entry.backup)
        output.bytes(entry.finderInfo.prefix(32))
        output.bytes([UInt8](repeating: 0, count: max(0, 32 - entry.finderInfo.count)))
        output.u32(entry.dataLength)
        output.u32(entry.resourceLength)
        output.u16(entry.offspring)
        output.u32(entry.ownerID)
        output.u32(entry.groupID)
        output.u32(entry.accessRights)
        output.string(MacRomanCodec.decode(entry.name) ?? "")
    }
}

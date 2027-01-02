// AppleDoubleSidecar.swift
// AFPServer
//
// In-place access to the AppleDouble (`._name`) files that hold a shared file's resource fork and
// FinderInfo on file systems without native ones.

#if !os(WASI)

import Dispatch
import Foundation
import AFPProtocol
import ClassicMacFormats
import Utilities

/// Runs an actor's work on its own serial dispatch queue, so blocking file system calls never
/// occupy a thread of Swift's fixed-width cooperative pool.
final class BlockingIOExecutor: SerialExecutor {
    private let queue: DispatchQueue

    init(label: String) {
        queue = DispatchQueue(label: label)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = unsafe asUnownedSerialExecutor()
        queue.async { unsafe job.runSynchronously(on: executor) }
    }
}

/// Where the resource fork and FinderInfo lie inside one `._name` file.
///
/// AppleDouble header file format (RFC 1740 section 3.1 and Appendix A; *AppleSingle/AppleDouble
/// Formats for Foreign Files Developer's Note*, Apple 1990): magic `0x00051607` (4), version (4),
/// filler (16), entry count (2), then one 12-byte descriptor per entry: ID (4), offset (4),
/// length (4), all big-endian. ID 2 is the resource fork, ID 9 the FinderInfo.
///
/// AfterTalk versions before this type stored the bare resource fork under the same name. Such a
/// file has no AppleDouble magic: it is read as a fork starting at offset 0, and converted by
/// ``makeWritable(at:)`` the first time it is opened for writing.
struct AppleDoubleSidecar {
    /// Offset of the resource fork's first byte.
    var forkOffset: UInt64
    /// Length of the resource fork.
    var forkLength: UInt64
    /// Offset of the resource fork's length field; `nil` for a bare fork.
    var forkLengthField: UInt64?
    /// Offset of the 32-byte FinderInfo, if the file has it.
    var finderInfoOffset: UInt64?
    /// The resource fork is the last thing in the file, so it can grow and shrink in place.
    var forkIsLast: Bool

    private static let magic: UInt32 = 0x0005_1607
    private static let headerLength = 26
    private static let descriptorLength = 12
    /// RFC 1740 defines 15 entry IDs; a larger count is not a file this code wrote or can use.
    private static let maxEntries = 64

    /// Read the layout of an open sidecar (an empty file is an empty bare fork).
    init(reading handle: FileHandle) throws {
        let fileLength = try handle.seekToEnd()
        // A bare fork, unless the header below says otherwise.
        forkOffset = 0
        forkLength = fileLength
        forkIsLast = true

        try handle.seek(toOffset: 0)
        let header = try handle.read(upToCount: Self.headerLength) ?? Data()
        guard header.count == Self.headerLength, header.readUInt32(at: 0) == Self.magic else { return }
        let count = Int(header.readUInt16(at: 24))
        guard count <= Self.maxEntries else {
            throw AFPVolumeError(.miscErr, "unusable AppleDouble file")
        }
        let table = try handle.read(upToCount: count * Self.descriptorLength) ?? Data()
        guard table.count == count * Self.descriptorLength else {
            throw AFPVolumeError(.miscErr, "truncated AppleDouble file")
        }

        forkLength = 0
        forkIsLast = false
        var otherEnd = UInt64(Self.headerLength + table.count)
        var fork: (offset: UInt64, length: UInt64)?
        for index in 0..<count {
            let at = index * Self.descriptorLength
            let offset = UInt64(table.readUInt32(at: at + 4))
            let length = UInt64(table.readUInt32(at: at + 8))
            switch table.readUInt32(at: at) {
            case 2:
                // Never trust a length that runs past the end of the file.
                fork = (offset, offset < fileLength ? min(length, fileLength - offset) : 0)
                forkLengthField = UInt64(Self.headerLength + at + 8)
            case 9 where length >= 32 && offset + 32 <= fileLength:
                finderInfoOffset = offset
                otherEnd = max(otherEnd, offset + length)
            default:
                otherEnd = max(otherEnd, offset + length)
            }
        }
        if let fork {
            forkOffset = fork.offset
            forkLength = fork.length
            forkIsLast = fork.offset >= otherEnd
        }
    }

    /// Whether the file can be written in place: AppleDouble, holding both entries, fork last.
    private var isWritable: Bool {
        forkLengthField != nil && finderInfoOffset != nil && forkIsLast
    }

    /// Make the file at `url` one that ``LocalForkHandle`` and ``writeFinderInfo(_:at:)`` can
    /// update in place, creating it or rewriting a bare fork or another layout. In-place updates
    /// matter because the fork may be open: replacing the file would leave that handle writing
    /// to a deleted one.
    static func makeWritable(at url: URL) throws {
        var finderInfo: Data?
        var fork: Data?
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let layout = try AppleDoubleSidecar(reading: handle)
            if layout.isWritable { return }
            if let offset = layout.finderInfoOffset {
                try handle.seek(toOffset: offset)
                finderInfo = try handle.read(upToCount: 32)
            }
            try handle.seek(toOffset: layout.forkOffset)
            fork = try handle.read(upToCount: Int(clamping: layout.forkLength))
        }
        // FinderInfo at 50 and the resource fork at 82, as macOS copyfile(3) writes it.
        try AppleDouble.buildMacOSCopyfile(finderInfo: finderInfo, resourceFork: fork)
            .write(to: url, options: .atomic)
    }

    /// The resource fork length of the file at `url`; 0 if there is none or it is unreadable.
    static func forkLength(at url: URL) -> Int64 {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        return Int64(clamping: (try? AppleDoubleSidecar(reading: handle))?.forkLength ?? 0)
    }

    /// The 32-byte FinderInfo in the file at `url`, or `nil` if there is none or it is all zero.
    static func finderInfo(at url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let offset = (try? AppleDoubleSidecar(reading: handle))?.finderInfoOffset,
              (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: 32),
              data.count == 32, data.contains(where: { $0 != 0 }) else { return nil }
        return data
    }

    /// Store 32 bytes of FinderInfo in the file at `url`, creating it if needed.
    static func writeFinderInfo(_ finderInfo: Data, at url: URL) throws {
        // Nothing to keep: no sidecar for a file that has neither fork nor FinderInfo.
        if !finderInfo.contains(where: { $0 != 0 }), !FileManager.default.fileExists(atPath: url.path) { return }
        try makeWritable(at: url)
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        guard let offset = try AppleDoubleSidecar(reading: handle).finderInfoOffset else {
            throw AFPVolumeError(.miscErr, "AppleDouble file has no FinderInfo entry")
        }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: finderInfo)
    }

    /// The value of the length field for a fork of `length` bytes. The field has 32 bits.
    /// A fork that is going to grow must pass this before anything is written past its end.
    static func lengthField(_ length: UInt64) throws -> UInt32 {
        guard let value = UInt32(exactly: length) else {
            throw AFPVolumeError(.diskFull, "resource fork too large for AppleDouble")
        }
        return value
    }

    /// Record a new resource fork length after the fork grew or shrank.
    func setForkLength(_ length: UInt64, in handle: FileHandle) throws {
        let value = try Self.lengthField(length)
        guard let field = forkLengthField else {
            throw AFPVolumeError(.diskFull, "AppleDouble file without a resource fork entry")
        }
        try handle.seek(toOffset: field)
        try handle.write(contentsOf: Data(value.bigEndianBytes))
    }
}

#endif // !os(WASI)

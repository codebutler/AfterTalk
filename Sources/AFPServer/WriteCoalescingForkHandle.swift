// WriteCoalescingForkHandle.swift
// AFPServer
//
// Joins the small consecutive writes of a file copy into large ones, for volumes whose every write
// is expensive.

import AFPProtocol
public import Foundation

/// A fork that collects consecutive writes and passes them on in one piece.
///
/// A Mac copies a file in `FPWrite` requests of a few KB (one ASP quantum is 4,624 bytes). The browser's
/// File System Access API copies the whole file for every write, so without this a copy takes time
/// proportional to the square of the file's size.
///
/// *Inside AppleTalk, 2nd Ed.* Ch. 13 lets a server buffer writes: `FPFlushFork` (p. 13-78) and
/// `FPCloseFork` (p. 13-62) write out what is left. Here that also happens before any other use of the
/// fork, when ``capacity`` is reached, and after ``idleTime`` without a write, so that other readers
/// of the file soon see it. A delayed write that fails is reported by the next call on the fork.
public actor WriteCoalescingForkHandle: ForkHandle {
    /// Bytes collected before they are written.
    static let capacity = 1024 * 1024

    private let base: any ForkHandle
    private let idleTime: Duration
    private var pendingOffset: Int64 = 0
    private var pending = Data()
    /// The write in progress; the ones after it wait, so the order is kept.
    private var writing: Task<Void, any Error>?
    private var idleTask: Task<Void, Never>?
    /// Error of a write that no caller was waiting for.
    private var lateError: (any Error)?

    /// - Parameters:
    ///   - base: The fork to write to.
    ///   - idleTime: How long collected data may wait for more.
    public init(_ base: any ForkHandle, idleTime: Duration = .seconds(1)) {
        self.base = base
        self.idleTime = idleTime
    }

    public func write(offset: Int64, data: Data) async throws -> Int64 {
        // The offset comes from the client (FPWriteExt, AFP 3.0), so the sums below must not overflow.
        let (end, isTooFar) = offset.addingReportingOverflow(Int64(data.count))
        guard offset >= 0, !isTooFar else {
            throw AFPVolumeError(.paramErr, "Write offset out of range")
        }
        if let error = takeLateError() { throw error }
        if !pending.isEmpty, offset != pendingOffset + Int64(pending.count) {
            try await writeOut()
        }
        // The state may have changed while waiting above, so check again without a suspension.
        guard pending.isEmpty || offset == pendingOffset + Int64(pending.count) else {
            try await writeOut()
            return try await base.write(offset: offset, data: data)
        }
        if pending.isEmpty { pendingOffset = offset }
        pending.append(data)
        if pending.count >= Self.capacity {
            try await writeOut()
        } else {
            scheduleIdleWrite()
        }
        return end
    }

    public func read(offset: Int64, length: Int32) async throws -> Data {
        try await writeOut()
        return try await base.read(offset: offset, length: length)
    }

    public func getLength() async throws -> Int64 {
        try await writeOut()
        return try await base.getLength()
    }

    public func setLength(_ length: Int64) async throws {
        try await writeOut()
        try await base.setLength(length)
    }

    public func flush() async throws {
        try await writeOut()
        try await base.flush()
    }

    public func sync() async throws {
        try await writeOut()
        try await base.sync()
    }

    public func close() async throws {
        try await close(reason: .client)
    }

    public func close(reason: ForkCloseReason) async throws {
        idleTask?.cancel()
        var failure: (any Error)?
        do { try await writeOut() } catch { failure = error }
        try await base.close(reason: reason)
        if let failure { throw failure }
    }

    /// Passes on what was collected so far, for a flush of the whole volume.
    func writePending() async throws {
        try await writeOut()
    }

    private func takeLateError() -> (any Error)? {
        defer { lateError = nil }
        return lateError
    }

    /// Writes everything collected so far and waits for it, and for writes started earlier.
    private func writeOut() async throws {
        idleTask?.cancel()
        idleTask = nil
        if !pending.isEmpty {
            let offset = pendingOffset
            let data = pending
            pending = Data()
            let previous = writing
            let base = base
            writing = Task {
                try await previous?.value
                _ = try await base.write(offset: offset, data: data)
            }
        }
        if let current = writing {
            do {
                try await current.value
                if writing == current { writing = nil }
            } catch {
                if writing == current { writing = nil }
                throw error
            }
        }
        if let error = takeLateError() { throw error }
    }

    private func scheduleIdleWrite() {
        idleTask?.cancel()
        idleTask = Task { [weak self, idleTime] in
            try? await Task.sleep(for: idleTime)
            guard !Task.isCancelled else { return }
            await self?.writeOutWhenIdle()
        }
    }

    private func writeOutWhenIdle() async {
        do { try await writeOut() } catch { lateError = error }
    }
}

/// The open forks of a volume that may still hold collected writes.
///
/// `FPFlush` writes out everything about a volume that is still in memory (*Inside AppleTalk, 2nd Ed.*,
/// Ch. 13, p. 13-77), which includes these.
public struct WriteCoalescingForks: Sendable {
    private struct Entry: Sendable {
        weak let fork: WriteCoalescingForkHandle?
    }

    private var entries: [Entry] = []

    public init() {}

    /// Joins the small writes to `base`, and remembers the fork for as long as it is open.
    public mutating func open(_ base: any ForkHandle) -> WriteCoalescingForkHandle {
        let fork = WriteCoalescingForkHandle(base)
        entries.removeAll { $0.fork == nil }
        entries.append(Entry(fork: fork))
        return fork
    }

    /// Writes out every fork, also after one of them failed, and throws the first error.
    public func writePending() async throws {
        var failure: (any Error)?
        for entry in entries {
            do { try await entry.fork?.writePending() } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
}

// DaemonPrintJobRecorder.swift
// AfterTalkDaemon

#if !os(WASI)

public import Foundation
import Utilities

/// The last 100 jobs that the daemon's printers received, newest first, for the list of print jobs.
public final class DaemonPrintJobRecorder: Sendable {
    /// One print job.
    public struct Entry: Codable, Sendable, Equatable {
        public let id: String
        public let title: String
        public let source: String
        public let byteCount: Int
        public let outputDetail: String
        public let receivedAt: Date

        public init(
            id: String = UUID().uuidString,
            title: String,
            source: String,
            byteCount: Int,
            outputDetail: String,
            receivedAt: Date = Date()
        ) {
            self.id = id
            self.title = title
            self.source = source
            self.byteCount = byteCount
            self.outputDetail = outputDetail
            self.receivedAt = receivedAt
        }
    }

    private let entries = Locked<[Entry]>([])

    public init() {}

    public func record(title: String, source: String, byteCount: Int, outputDetail: String) {
        entries.withLock { entries in
            entries.insert(
                Entry(
                    title: title,
                    source: source,
                    byteCount: byteCount,
                    outputDetail: outputDetail
                ),
                at: 0
            )
            if entries.count > 100 {
                entries.removeLast(entries.count - 100)
            }
        }
    }

    public func list() -> [Entry] {
        entries.withLock { $0 }
    }
}

#endif

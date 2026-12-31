// DaemonPrintJobRecorder.swift
// AfterTalkDaemon

#if !os(WASI)

public import Foundation

/// Thread-safe recorder capturing received virtual printer jobs for daemon / MCP inspection.
public final class DaemonPrintJobRecorder: @unchecked Sendable {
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

    private let lock = NSLock()
    private var entries: [Entry] = []

    public init() {}

    public func record(title: String, source: String, byteCount: Int, outputDetail: String) {
        lock.withLock {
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
        lock.withLock { entries }
    }
}

#endif

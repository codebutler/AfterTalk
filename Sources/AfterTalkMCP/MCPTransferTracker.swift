// MCPTransferTracker.swift
// AfterTalkMCP
//
// Live AFP transfer progress tracker backing both:
// 1. Subscribable `aftertalk://transfers` MCP resource snapshots (notified via MCPEventBus).
// 2. Per-request MCP `notifications/progress` callbacks (`_meta.progressToken`) wired to
//    `AFPSession.ProgressHandler` during `afp_transfer` uploads and downloads.

#if !os(WASI)
public import Foundation
public import MCP
import AFPSession
import Utilities

/// Callback bridging backend transfer progress into the active MCP `Server.HandlerContext.reportProgress`.
public typealias MCPProgressReporter = @Sendable (_ progress: Double, _ total: Double?, _ message: String?) async -> Void

/// Snapshot of one active or recently completed AFP transfer exposed via `aftertalk://transfers`.
public struct MCPTransferRecord: Codable, Sendable, Equatable {
    public let transferID: String
    public let direction: String
    public let source: String
    public let destination: String
    public var phase: String
    public var bytesTransferred: Int64
    public var totalBytes: Int64
    public var percent: Double
    public var elapsedSeconds: Double
    public var bytesPerSecond: Double
    public let startedAt: Date
    public var updatedAt: Date
    public var completedAt: Date?
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case direction
        case source
        case destination
        case phase
        case bytesTransferred = "bytes_transferred"
        case totalBytes = "total_bytes"
        case percent
        case elapsedSeconds = "elapsed_seconds"
        case bytesPerSecond = "bytes_per_second"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
        case completedAt = "completed_at"
        case error
    }
}

/// Actor tracking active and recently completed file transfers for `AfterTalkMCP`.
///
/// Throttles `aftertalk://transfers` resource-updated invalidations on ``MCPEventBus``
/// so large multi-megabyte AFP transfers stream smooth progress updates without flooding
/// MCP notification queues.
public actor MCPTransferTracker {
    private let eventBus: MCPEventBus
    private var nextID: Int = 1
    private var active: [String: MCPTransferRecord] = [:]
    private var recent: [MCPTransferRecord] = []
    private let maxRecent: Int = 25
    private var lastNotifyAt: Date = .distantPast
    private let minNotifyIntervalSeconds: TimeInterval = 0.15

    public init(eventBus: MCPEventBus) {
        self.eventBus = eventBus
    }

    /// Register a new active transfer and publish an immediate `aftertalk://transfers` update.
    public func begin(
        direction: String,
        source: String,
        destination: String,
        totalBytes: Int64 = 0,
        phase: String = "extracting"
    ) async -> String {
        let id = "xfer_\(nextID)"
        nextID += 1
        let now = Date()
        let record = MCPTransferRecord(
            transferID: id,
            direction: direction,
            source: source,
            destination: destination,
            phase: phase,
            bytesTransferred: 0,
            totalBytes: max(0, totalBytes),
            percent: 0,
            elapsedSeconds: 0,
            bytesPerSecond: 0,
            startedAt: now,
            updatedAt: now,
            completedAt: nil,
            error: nil
        )
        active[id] = record
        lastNotifyAt = now
        await eventBus.notifyResourceUpdated("aftertalk://transfers")
        return id
    }

    /// Update byte progress and/or phase for an active transfer.
    public func update(
        transferID: String,
        bytesTransferred: Int64,
        totalBytes: Int64? = nil,
        phase: String? = nil,
        forceNotify: Bool = false
    ) async {
        guard var rec = active[transferID] else { return }
        let now = Date()
        let effectiveTotal = max(rec.totalBytes, totalBytes ?? rec.totalBytes)
        let clampedBytes = max(0, bytesTransferred)
        let elapsed = max(0.001, now.timeIntervalSince(rec.startedAt))
        let pct: Double
        if effectiveTotal > 0 {
            pct = min(100.0, max(0.0, (Double(clampedBytes) / Double(effectiveTotal)) * 100.0))
        } else {
            pct = 0.0
        }

        let phaseChanged = (phase != nil && phase != rec.phase)
        if let phase { rec.phase = phase }
        rec.bytesTransferred = clampedBytes
        rec.totalBytes = effectiveTotal
        rec.percent = (pct * 10.0).rounded() / 10.0
        rec.elapsedSeconds = (elapsed * 100.0).rounded() / 100.0
        rec.bytesPerSecond = (Double(clampedBytes) / elapsed).rounded()
        rec.updatedAt = now
        active[transferID] = rec

        if forceNotify || phaseChanged || now.timeIntervalSince(lastNotifyAt) >= minNotifyIntervalSeconds {
            lastNotifyAt = now
            await eventBus.notifyResourceUpdated("aftertalk://transfers")
        }
    }

    /// Mark a transfer as completed and move it from `active` to `recent`.
    public func complete(transferID: String, finalBytes: Int64? = nil) async {
        guard var rec = active.removeValue(forKey: transferID) else { return }
        let now = Date()
        let total = max(rec.totalBytes, finalBytes ?? rec.bytesTransferred)
        let elapsed = max(0.001, now.timeIntervalSince(rec.startedAt))
        rec.phase = "completed"
        rec.bytesTransferred = total
        rec.totalBytes = total
        rec.percent = 100.0
        rec.elapsedSeconds = (elapsed * 100.0).rounded() / 100.0
        rec.bytesPerSecond = (Double(total) / elapsed).rounded()
        rec.updatedAt = now
        rec.completedAt = now
        appendRecent(rec)
        lastNotifyAt = now
        await eventBus.notifyResourceUpdated("aftertalk://transfers")
    }

    /// Mark a transfer as failed and move it from `active` to `recent`.
    public func fail(transferID: String, error: String) async {
        guard var rec = active.removeValue(forKey: transferID) else { return }
        let now = Date()
        let elapsed = max(0.001, now.timeIntervalSince(rec.startedAt))
        rec.phase = "failed"
        rec.elapsedSeconds = (elapsed * 100.0).rounded() / 100.0
        rec.updatedAt = now
        rec.completedAt = now
        rec.error = error
        appendRecent(rec)
        lastNotifyAt = now
        await eventBus.notifyResourceUpdated("aftertalk://transfers")
    }

    /// Produce the JSON snapshot served by `aftertalk://transfers`.
    public func snapshot() -> Value {
        let activeSorted = active.values.sorted { $0.startedAt < $1.startedAt }
        return .object([
            "active_count": .int(activeSorted.count),
            "recent_count": .int(recent.count),
            "active": .array(activeSorted.map { MCPValueCodec.encodeValue($0) }),
            "recent": .array(recent.map { MCPValueCodec.encodeValue($0) }),
        ])
    }

    private func appendRecent(_ record: MCPTransferRecord) {
        recent.insert(record, at: 0)
        if recent.count > maxRecent {
            recent.removeLast(recent.count - maxRecent)
        }
    }
}

/// Bridges synchronous `AFPSession.ProgressHandler` callbacks into async ``MCPTransferTracker``
/// updates and per-call MCP `notifications/progress` reports with light time throttling.
final class MCPAFPProgressBridge: ProgressHandler, Sendable {
    private let transferID: String
    private let phaseLabel: String
    private let tracker: MCPTransferTracker
    private let reporter: MCPProgressReporter?
    private let lastDispatched = Locked(Date.distantPast)
    private let minInterval: TimeInterval = 0.12

    init(
        transferID: String,
        phaseLabel: String,
        tracker: MCPTransferTracker,
        reporter: MCPProgressReporter?
    ) {
        self.transferID = transferID
        self.phaseLabel = phaseLabel
        self.tracker = tracker
        self.reporter = reporter
    }

    func update(bytesTransferred: Int64, totalBytes: Int64?) {
        let now = Date()
        let isFinal = (totalBytes != nil && totalBytes! > 0 && bytesTransferred >= totalBytes!)
        let shouldDispatch: Bool = lastDispatched.withLock { lastDispatched in
            if isFinal || now.timeIntervalSince(lastDispatched) >= minInterval {
                lastDispatched = now
                return true
            }
            return false
        }
        guard shouldDispatch else { return }

        let tid = transferID
        let phase = phaseLabel
        let trk = tracker
        let rep = reporter
        Task {
            await trk.update(
                transferID: tid,
                bytesTransferred: bytesTransferred,
                totalBytes: totalBytes,
                phase: phase,
                forceNotify: isFinal
            )
            if let rep {
                let totalDouble = totalBytes.map { Double($0) }
                let msg: String
                if let total = totalBytes, total > 0 {
                    let pct = Int(((Double(bytesTransferred) / Double(total)) * 100.0).rounded())
                    msg = "\(phase): \(bytesTransferred)/\(total) bytes (\(pct)%)"
                } else {
                    msg = "\(phase): \(bytesTransferred) bytes"
                }
                await rep(Double(bytesTransferred), totalDouble, msg)
            }
        }
    }

    func complete() {
        // Final completion is reported deterministically by transferFile() before returning.
    }

    func failed(_ error: any Error) {
        // Failure is recorded deterministically by transferFile() catch handler.
    }
}
#endif

// TransferProgress.swift
// Shared
//
// Protocol and types for tracking file transfer progress.
// Can be implemented by CLI (terminal progress bar), GUI (progress view), etc.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Progress update for file transfers
public struct TransferProgressUpdate: Sendable {
    /// Current phase of the transfer
    public let phase: TransferPhase

    /// Bytes transferred so far
    public let bytesTransferred: Int64

    /// Total bytes to transfer (nil if unknown)
    public let totalBytes: Int64?

    /// Number of files processed (for multi-file transfers)
    public let filesProcessed: Int

    /// Total number of files (for multi-file transfers)
    public let totalFiles: Int?

    /// Current file being processed
    public let currentFile: String?

    /// Transfer speed in bytes per second (nil if not yet calculated)
    public let bytesPerSecond: Double?

    /// Progress fraction (0.0 to 1.0), nil if indeterminate
    public var progress: Double? {
        guard let total = totalBytes, total > 0 else { return nil }
        return Double(bytesTransferred) / Double(total)
    }

    /// Estimated time remaining in seconds, nil if unknown
    public var estimatedTimeRemaining: TimeInterval? {
        guard let total = totalBytes, let speed = bytesPerSecond, speed > 0 else { return nil }
        let remaining = total - bytesTransferred
        return Double(remaining) / speed
    }

    public init(
        phase: TransferPhase,
        bytesTransferred: Int64,
        totalBytes: Int64? = nil,
        filesProcessed: Int = 0,
        totalFiles: Int? = nil,
        currentFile: String? = nil,
        bytesPerSecond: Double? = nil
    ) {
        self.phase = phase
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.filesProcessed = filesProcessed
        self.totalFiles = totalFiles
        self.currentFile = currentFile
        self.bytesPerSecond = bytesPerSecond
    }
}

/// Phase of a file transfer operation
public enum TransferPhase: Sendable {
    /// Scanning files/directories to calculate total size
    case scanning

    /// Creating directories
    case creatingDirectories

    /// Transferring file data
    case transferring

    /// Writing metadata (FinderInfo, resource fork)
    case metadata

    /// Transfer complete
    case complete

    /// Transfer failed
    case failed(any Error)

    public var description: String {
        switch self {
        case .scanning: return "Scanning"
        case .creatingDirectories: return "Creating directories"
        case .transferring: return "Transferring"
        case .metadata: return "Writing metadata"
        case .complete: return "Complete"
        case .failed(let error):
            #if os(WASI) // FoundationEssentials has no localizedDescription
            return "Failed: \(error)"
            #else
            return "Failed: \(error.localizedDescription)"
            #endif
        }
    }
}

/// Protocol for receiving transfer progress updates
public protocol TransferProgressHandler: Sendable {
    /// Called when transfer progress is updated
    /// - Parameter update: The progress update
    func handleProgress(_ update: TransferProgressUpdate) async
}

/// A simple progress handler that stores the latest update
public actor SimpleProgressTracker: TransferProgressHandler {
    public private(set) var latestUpdate: TransferProgressUpdate?
    public private(set) var startTime: Date?

    public init() {}

    public func handleProgress(_ update: TransferProgressUpdate) async {
        if startTime == nil {
            startTime = Date()
        }
        latestUpdate = update
    }

    /// Total elapsed time since transfer started
    public var elapsedTime: TimeInterval? {
        startTime.map { Date().timeIntervalSince($0) }
    }

    /// Reset the tracker for a new transfer
    public func reset() {
        latestUpdate = nil
        startTime = nil
    }
}

/// Closure-based progress handler for simple use cases
public struct ClosureProgressHandler: TransferProgressHandler {
    private let handler: @Sendable (TransferProgressUpdate) async -> Void

    public init(_ handler: @escaping @Sendable (TransferProgressUpdate) async -> Void) {
        self.handler = handler
    }

    public func handleProgress(_ update: TransferProgressUpdate) async {
        await handler(update)
    }
}

// MARK: - Transfer Statistics

/// Statistics for a completed transfer
public struct TransferStatistics: Sendable {
    /// Total bytes transferred
    public let totalBytes: Int64

    /// Number of files transferred
    public let fileCount: Int

    /// Number of directories created
    public let directoryCount: Int

    /// Total time taken
    public let duration: TimeInterval

    /// Average transfer speed in bytes per second
    public var averageSpeed: Double {
        guard duration > 0 else { return 0 }
        return Double(totalBytes) / duration
    }

    public init(
        totalBytes: Int64,
        fileCount: Int,
        directoryCount: Int = 0,
        duration: TimeInterval
    ) {
        self.totalBytes = totalBytes
        self.fileCount = fileCount
        self.directoryCount = directoryCount
        self.duration = duration
    }
}

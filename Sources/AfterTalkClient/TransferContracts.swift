// TransferContracts.swift
// AfterTalkClient
//
// The value types the CLI and the GUI share for file operations.
//
// The point of these is that a transfer's inputs are fixed before it starts.
// Both frontends previously read the "current directory" and the "selected
// item" while the transfer was already running, so navigating during a copy
// could redirect it at a different file. A request captures what it is moving,
// where, and what to do about collisions, and nothing it reads can change
// underneath it.

public import Foundation

/// Identifies a particular connection, including which incarnation of it.
///
/// Server-side handles — fork references, volume IDs, directory IDs — are only
/// meaningful within one connection. After a reconnect the same numbers refer to
/// something else, so anything holding them records the generation they came
/// from and checks before reuse.
public struct ConnectionIdentity: Hashable, Sendable {
    /// Stable for the lifetime of one application-level connection.
    public let applicationID: UUID
    /// Advances every time the underlying transport reconnects.
    public let generation: UInt64

    public init(applicationID: UUID, generation: UInt64) {
        self.applicationID = applicationID
        self.generation = generation
    }

    /// Whether handles obtained under `other` are still usable here.
    public func isSameIncarnation(as other: ConnectionIdentity) -> Bool {
        applicationID == other.applicationID && generation == other.generation
    }
}

/// A reference to a remote file or directory that does not depend on a row
/// index or on the browser's current directory.
public struct RemoteItemReference: Hashable, Sendable {
    public let connection: ConnectionIdentity
    public let volumeID: UInt16
    /// The directory the item lives in, not wherever the UI happens to be.
    public let parentDirectoryID: UInt32
    /// The server's node ID for the item, when it supplied one.
    public let nodeID: UInt32?
    public let name: String
    public let isDirectory: Bool

    public init(
        connection: ConnectionIdentity,
        volumeID: UInt16,
        parentDirectoryID: UInt32,
        nodeID: UInt32?,
        name: String,
        isDirectory: Bool
    ) {
        self.connection = connection
        self.volumeID = volumeID
        self.parentDirectoryID = parentDirectoryID
        self.nodeID = nodeID
        self.name = name
        self.isDirectory = isDirectory
    }
}

/// What to do when the destination already exists.
public enum CollisionPolicy: Sendable, Equatable {
    /// Fail rather than touch the existing file. The default everywhere,
    /// because an unattended operation must not destroy data on a guess.
    case fail
    /// Replace the existing destination.
    case replace
    /// Skip this entry and continue, reporting it as skipped.
    case skip
}

/// Which metadata a transfer should carry.
public struct MetadataOptions: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let resourceFork = MetadataOptions(rawValue: 1 << 0)
    public static let finderInfo = MetadataOptions(rawValue: 1 << 1)
    public static let timestamps = MetadataOptions(rawValue: 1 << 2)

    public static let all: MetadataOptions = [.resourceFork, .finderInfo, .timestamps]
}

/// Everything a transfer needs, captured before it runs.
public struct TransferRequest: Sendable {
    public enum Direction: Sendable {
        case download(remote: RemoteItemReference, localDestination: URL)
        case upload(localSource: URL, destinationDirectoryID: UInt32, name: String)
    }

    public let direction: Direction
    public let collisionPolicy: CollisionPolicy
    public let metadata: MetadataOptions
    /// Nil means unknown; used only for progress reporting.
    public let expectedByteCount: Int64?

    public init(
        direction: Direction,
        collisionPolicy: CollisionPolicy = .fail,
        metadata: MetadataOptions = .all,
        expectedByteCount: Int64? = nil
    ) {
        self.direction = direction
        self.collisionPolicy = collisionPolicy
        self.metadata = metadata
        self.expectedByteCount = expectedByteCount
    }
}

/// What happened to one entry.
public enum EntryOutcome: Sendable, Equatable {
    case succeeded
    case skipped(reason: String)
    case failed(message: String)
}

/// The result of an operation.
///
/// These are deliberately separate cases rather than a Bool plus an error.
/// Cancellation is not a failure, a partial result is not a success, and a
/// mutation whose result is unknown is neither — and callers that cannot tell
/// them apart end up reporting one as another.
public enum OperationOutcome: Sendable {
    /// Everything asked for completed.
    case succeeded(bytesTransferred: Int64)

    /// The caller cancelled. `completed` lists entries that finished before the
    /// cancellation took effect; they are real and still on disk.
    case cancelled(completed: [String], partialEntry: String?)

    /// Nothing was accomplished.
    case failed(message: String)

    /// Some entries succeeded and some did not.
    case partial(results: [(entry: String, outcome: EntryOutcome)])

    /// A remote mutation was issued but its result is unknown — typically an
    /// ambiguous disconnect after the request went out.
    ///
    /// This must never be retried automatically: the operation may already have
    /// happened, and repeating it could apply it twice.
    case uncertain(operation: String, detail: String)

    /// Whether a command should exit non-zero for this outcome.
    public var isSuccess: Bool {
        if case .succeeded = self { return true }
        return false
    }

    public var summary: String {
        switch self {
        case .succeeded(let bytes):
            return "completed (\(bytes) bytes)"
        case .cancelled(let completed, let partial):
            var text = "cancelled after \(completed.count) item(s)"
            if let partial {
                text += "; \(partial) was left incomplete"
            }
            return text
        case .failed(let message):
            return "failed: \(message)"
        case .partial(let results):
            let failures = results.filter {
                if case .failed = $0.outcome { return true }
                return false
            }
            return "completed with \(failures.count) failed item(s) of \(results.count)"
        case .uncertain(let operation, let detail):
            return "\(operation) may or may not have completed: \(detail). Verify before retrying."
        }
    }
}

/// Progress, reported independently of the final result.
public struct TransferProgress: Sendable {
    public let bytesTransferred: Int64
    public let totalBytes: Int64?
    public let entriesCompleted: Int
    public let totalEntries: Int?
    public let currentEntry: String?

    public init(
        bytesTransferred: Int64,
        totalBytes: Int64?,
        entriesCompleted: Int,
        totalEntries: Int?,
        currentEntry: String?
    ) {
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.entriesCompleted = entriesCompleted
        self.totalEntries = totalEntries
        self.currentEntry = currentEntry
    }

    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1.0, Double(bytesTransferred) / Double(totalBytes))
    }
}

/// Errors the transfer service raises.
public enum TransferError: Error, LocalizedError {
    /// The destination exists and the policy did not permit replacing it.
    case destinationExists(URL)
    /// The remote fork ended before the expected number of bytes arrived.
    case prematureEndOfFile(expected: Int64, received: Int64)
    /// The file is larger than AFP 2.x can address.
    case fileTooLarge(size: Int64, limit: Int64)
    /// Metadata could not be preserved.
    case metadataFailed(String)
    /// The connection changed under the operation.
    case staleConnection

    public var errorDescription: String? {
        switch self {
        case .destinationExists(let url):
            return "\(url.lastPathComponent) already exists"
        case .prematureEndOfFile(let expected, let received):
            return "the server stopped sending after \(received) of \(expected) bytes"
        case .fileTooLarge(let size, let limit):
            return "\(size) bytes exceeds the \(limit)-byte limit of AFP 2.x"
        case .metadataFailed(let detail):
            return "metadata could not be preserved: \(detail)"
        case .staleConnection:
            return "the connection was replaced while the operation was in progress"
        }
    }
}

/// Limits imposed by AFP 2.x.
public enum AFPLimits {
    /// Fork offsets and lengths are signed 32-bit, so a fork cannot exceed
    /// 2 GiB - 1. Checking before a transfer starts is what turns "trapped on a
    /// conversion" into "rejected with a reason".
    public static let maximumForkSize: Int64 = Int64(Int32.max)
}

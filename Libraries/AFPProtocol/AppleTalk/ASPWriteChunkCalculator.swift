// ASPWriteChunkCalculator.swift
// AfterTalk
//
// Pure functions for calculating ASP write data chunks
// These functions are network-independent and fully testable

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Pure functions for calculating write data chunks during ASP Write flow
public enum ASPWriteChunkCalculator {

    /// Result of a chunk calculation
    public struct ChunkResult: Sendable, Equatable {
        /// Start offset in the data
        public let startOffset: Int
        /// End offset in the data (exclusive)
        public let endOffset: Int
        /// Size of the chunk
        public let chunkSize: Int
        /// Whether this is the final chunk (endOffset == dataSize)
        public let isFinal: Bool

        public init(startOffset: Int, endOffset: Int, dataSize: Int) {
            self.startOffset = startOffset
            self.endOffset = endOffset
            self.chunkSize = endOffset - startOffset
            self.isFinal = endOffset >= dataSize
        }

        /// Create a Range for extracting data
        public var range: Range<Int> {
            return startOffset..<endOffset
        }
    }

    /// Calculate the next chunk to send
    /// - Parameters:
    ///   - dataSize: Total size of the data to send
    ///   - currentOffset: Current offset in the data (bytes already sent)
    ///   - requestedBufferSize: Buffer size requested by server in WriteContinue
    /// - Returns: ChunkResult describing the chunk to send, or nil if no data remaining
    public static func calculateChunk(
        dataSize: Int,
        currentOffset: Int,
        requestedBufferSize: Int
    ) -> ChunkResult? {
        // Validate inputs
        guard dataSize > 0 else { return nil }
        guard currentOffset >= 0 else { return nil }
        guard currentOffset < dataSize else { return nil }
        guard requestedBufferSize > 0 else { return nil }

        // Calculate end offset (min of data remaining and requested buffer)
        let remaining = dataSize - currentOffset
        let chunkSize = min(remaining, requestedBufferSize)
        let endOffset = currentOffset + chunkSize

        return ChunkResult(
            startOffset: currentOffset,
            endOffset: endOffset,
            dataSize: dataSize
        )
    }

    /// Calculate the total number of chunks needed to send data
    /// - Parameters:
    ///   - dataSize: Total size of the data
    ///   - chunkSize: Size of each chunk (typically from WriteContinue)
    /// - Returns: Number of chunks needed (at least 1 for non-empty data)
    public static func numberOfChunks(dataSize: Int, chunkSize: Int) -> Int {
        guard dataSize > 0 else { return 0 }
        guard chunkSize > 0 else { return 0 }
        return (dataSize + chunkSize - 1) / chunkSize  // Ceiling division
    }

    /// Check if all data has been sent
    /// - Parameters:
    ///   - dataSize: Total size of the data
    ///   - bytesSent: Number of bytes already sent
    /// - Returns: true if all data has been sent
    public static func isComplete(dataSize: Int, bytesSent: Int) -> Bool {
        return bytesSent >= dataSize
    }

    /// Calculate remaining bytes to send
    /// - Parameters:
    ///   - dataSize: Total size of the data
    ///   - bytesSent: Number of bytes already sent
    /// - Returns: Number of bytes remaining (0 if complete)
    public static func remainingBytes(dataSize: Int, bytesSent: Int) -> Int {
        return max(0, dataSize - bytesSent)
    }
}

// MARK: - Write Progress Tracker

/// Tracks progress of an ASP write operation
/// This is a value type that can be used to track state without actors
public struct ASPWriteProgressTracker: Sendable, Equatable {
    /// Total size of data to write
    public let totalSize: Int

    /// Number of bytes sent so far
    public private(set) var bytesSent: Int

    /// Number of chunks sent
    public private(set) var chunksSent: Int

    public init(totalSize: Int) {
        self.totalSize = totalSize
        self.bytesSent = 0
        self.chunksSent = 0
    }

    /// Record that a chunk was sent
    /// - Parameter chunkSize: Size of the chunk that was sent
    /// - Returns: New tracker with updated state
    public func advancedBy(_ chunkSize: Int) -> ASPWriteProgressTracker {
        var copy = self
        copy.bytesSent += chunkSize
        copy.chunksSent += 1
        return copy
    }

    /// Check if the write is complete
    public var isComplete: Bool {
        return bytesSent >= totalSize
    }

    /// Remaining bytes to send
    public var remaining: Int {
        return max(0, totalSize - bytesSent)
    }

    /// Progress as a percentage (0.0 to 1.0)
    public var progress: Double {
        guard totalSize > 0 else { return 1.0 }
        return min(1.0, Double(bytesSent) / Double(totalSize))
    }

    /// Get the next chunk based on requested buffer size
    /// - Parameter requestedBufferSize: Buffer size from WriteContinue
    /// - Returns: ChunkResult if more data to send, nil if complete
    public func nextChunk(requestedBufferSize: Int) -> ASPWriteChunkCalculator.ChunkResult? {
        return ASPWriteChunkCalculator.calculateChunk(
            dataSize: totalSize,
            currentOffset: bytesSent,
            requestedBufferSize: requestedBufferSize
        )
    }
}

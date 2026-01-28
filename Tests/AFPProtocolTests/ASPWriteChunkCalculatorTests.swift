// ASPWriteChunkCalculatorTests.swift
// AfterTalk Tests
//
// Tests for ASP write chunk calculation functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("ASP Write Chunk Calculator Tests")
struct ASPWriteChunkCalculatorTests {

    // MARK: - calculateChunk() Tests

    @Suite("Calculate Chunk")
    struct CalculateChunkTests {

        @Test("Basic chunk calculation at offset 0")
        func basicChunkAtZero() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 0,
                requestedBufferSize: 200
            )

            #expect(result != nil)
            #expect(result?.startOffset == 0)
            #expect(result?.endOffset == 200)
            #expect(result?.chunkSize == 200)
            #expect(result?.isFinal == false)
        }

        @Test("Chunk calculation at middle offset")
        func chunkAtMiddle() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 400,
                requestedBufferSize: 200
            )

            #expect(result != nil)
            #expect(result?.startOffset == 400)
            #expect(result?.endOffset == 600)
            #expect(result?.chunkSize == 200)
            #expect(result?.isFinal == false)
        }

        @Test("Final chunk smaller than buffer")
        func finalChunkSmaller() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 900,
                requestedBufferSize: 200
            )

            #expect(result != nil)
            #expect(result?.startOffset == 900)
            #expect(result?.endOffset == 1000)
            #expect(result?.chunkSize == 100)
            #expect(result?.isFinal == true)
        }

        @Test("Exact final chunk")
        func exactFinalChunk() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 800,
                requestedBufferSize: 200
            )

            #expect(result != nil)
            #expect(result?.startOffset == 800)
            #expect(result?.endOffset == 1000)
            #expect(result?.chunkSize == 200)
            #expect(result?.isFinal == true)
        }

        @Test("Single byte chunk")
        func singleByteChunk() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1,
                currentOffset: 0,
                requestedBufferSize: 578
            )

            #expect(result != nil)
            #expect(result?.startOffset == 0)
            #expect(result?.endOffset == 1)
            #expect(result?.chunkSize == 1)
            #expect(result?.isFinal == true)
        }

        @Test("Returns nil for zero data size")
        func nilForZeroDataSize() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 0,
                currentOffset: 0,
                requestedBufferSize: 200
            )

            #expect(result == nil)
        }

        @Test("Returns nil for negative offset")
        func nilForNegativeOffset() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: -1,
                requestedBufferSize: 200
            )

            #expect(result == nil)
        }

        @Test("Returns nil for offset at data size")
        func nilForOffsetAtDataSize() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 1000,
                requestedBufferSize: 200
            )

            #expect(result == nil)
        }

        @Test("Returns nil for offset beyond data size")
        func nilForOffsetBeyondDataSize() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 1001,
                requestedBufferSize: 200
            )

            #expect(result == nil)
        }

        @Test("Returns nil for zero buffer size")
        func nilForZeroBufferSize() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 0,
                requestedBufferSize: 0
            )

            #expect(result == nil)
        }

        @Test("Large buffer size with small data")
        func largeBufferSmallData() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 50,
                currentOffset: 0,
                requestedBufferSize: 578
            )

            #expect(result != nil)
            #expect(result?.chunkSize == 50)
            #expect(result?.isFinal == true)
        }

        @Test("Typical ATP max user data size")
        func typicalATPMaxSize() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 10000,
                currentOffset: 0,
                requestedBufferSize: 578
            )

            #expect(result != nil)
            #expect(result?.chunkSize == 578)
            #expect(result?.isFinal == false)
        }

        @Test("Range property returns correct range")
        func rangePropertyCorrect() {
            let result = ASPWriteChunkCalculator.calculateChunk(
                dataSize: 1000,
                currentOffset: 100,
                requestedBufferSize: 200
            )

            #expect(result != nil)
            #expect(result?.range == 100..<300)
        }
    }

    // MARK: - numberOfChunks() Tests

    @Suite("Number of Chunks")
    struct NumberOfChunksTests {

        @Test("Exact division")
        func exactDivision() {
            let count = ASPWriteChunkCalculator.numberOfChunks(dataSize: 1000, chunkSize: 200)
            #expect(count == 5)
        }

        @Test("With remainder")
        func withRemainder() {
            let count = ASPWriteChunkCalculator.numberOfChunks(dataSize: 1001, chunkSize: 200)
            #expect(count == 6)
        }

        @Test("Single chunk")
        func singleChunk() {
            let count = ASPWriteChunkCalculator.numberOfChunks(dataSize: 100, chunkSize: 200)
            #expect(count == 1)
        }

        @Test("Zero data size returns zero")
        func zeroDataSize() {
            let count = ASPWriteChunkCalculator.numberOfChunks(dataSize: 0, chunkSize: 200)
            #expect(count == 0)
        }

        @Test("Zero chunk size returns zero")
        func zeroChunkSize() {
            let count = ASPWriteChunkCalculator.numberOfChunks(dataSize: 1000, chunkSize: 0)
            #expect(count == 0)
        }

        @Test("Single byte per chunk")
        func singleBytePerChunk() {
            let count = ASPWriteChunkCalculator.numberOfChunks(dataSize: 5, chunkSize: 1)
            #expect(count == 5)
        }

        @Test("Large data typical chunk size")
        func largeDataTypicalChunk() {
            // 10KB at 578 bytes per chunk
            let count = ASPWriteChunkCalculator.numberOfChunks(dataSize: 10240, chunkSize: 578)
            #expect(count == 18)  // ceil(10240/578) = 18
        }
    }

    // MARK: - isComplete() Tests

    @Suite("Is Complete")
    struct IsCompleteTests {

        @Test("Complete when equal")
        func completeWhenEqual() {
            #expect(ASPWriteChunkCalculator.isComplete(dataSize: 1000, bytesSent: 1000) == true)
        }

        @Test("Complete when over")
        func completeWhenOver() {
            #expect(ASPWriteChunkCalculator.isComplete(dataSize: 1000, bytesSent: 1001) == true)
        }

        @Test("Not complete when under")
        func notCompleteWhenUnder() {
            #expect(ASPWriteChunkCalculator.isComplete(dataSize: 1000, bytesSent: 999) == false)
        }

        @Test("Complete with zero data size")
        func completeWithZeroDataSize() {
            #expect(ASPWriteChunkCalculator.isComplete(dataSize: 0, bytesSent: 0) == true)
        }
    }

    // MARK: - remainingBytes() Tests

    @Suite("Remaining Bytes")
    struct RemainingBytesTests {

        @Test("Basic remaining")
        func basicRemaining() {
            #expect(ASPWriteChunkCalculator.remainingBytes(dataSize: 1000, bytesSent: 600) == 400)
        }

        @Test("Zero remaining")
        func zeroRemaining() {
            #expect(ASPWriteChunkCalculator.remainingBytes(dataSize: 1000, bytesSent: 1000) == 0)
        }

        @Test("Over-sent returns zero")
        func overSentReturnsZero() {
            #expect(ASPWriteChunkCalculator.remainingBytes(dataSize: 1000, bytesSent: 1500) == 0)
        }

        @Test("Full remaining")
        func fullRemaining() {
            #expect(ASPWriteChunkCalculator.remainingBytes(dataSize: 1000, bytesSent: 0) == 1000)
        }
    }

    // MARK: - ChunkResult Equatable Tests

    @Suite("ChunkResult Equatable")
    struct ChunkResultEquatableTests {

        @Test("Equal results")
        func equalResults() {
            let result1 = ASPWriteChunkCalculator.ChunkResult(startOffset: 0, endOffset: 100, dataSize: 200)
            let result2 = ASPWriteChunkCalculator.ChunkResult(startOffset: 0, endOffset: 100, dataSize: 200)
            #expect(result1 == result2)
        }

        @Test("Different start offset")
        func differentStartOffset() {
            let result1 = ASPWriteChunkCalculator.ChunkResult(startOffset: 0, endOffset: 100, dataSize: 200)
            let result2 = ASPWriteChunkCalculator.ChunkResult(startOffset: 50, endOffset: 100, dataSize: 200)
            #expect(result1 != result2)
        }

        @Test("Different end offset")
        func differentEndOffset() {
            let result1 = ASPWriteChunkCalculator.ChunkResult(startOffset: 0, endOffset: 100, dataSize: 200)
            let result2 = ASPWriteChunkCalculator.ChunkResult(startOffset: 0, endOffset: 150, dataSize: 200)
            #expect(result1 != result2)
        }

        @Test("Different isFinal")
        func differentIsFinal() {
            let result1 = ASPWriteChunkCalculator.ChunkResult(startOffset: 0, endOffset: 100, dataSize: 100)  // isFinal = true
            let result2 = ASPWriteChunkCalculator.ChunkResult(startOffset: 0, endOffset: 100, dataSize: 200)  // isFinal = false
            #expect(result1 != result2)
        }
    }
}

// MARK: - Write Progress Tracker Tests

@Suite("ASP Write Progress Tracker Tests")
struct ASPWriteProgressTrackerTests {

    @Test("Initial state")
    func initialState() {
        let tracker = ASPWriteProgressTracker(totalSize: 1000)

        #expect(tracker.totalSize == 1000)
        #expect(tracker.bytesSent == 0)
        #expect(tracker.chunksSent == 0)
        #expect(tracker.isComplete == false)
        #expect(tracker.remaining == 1000)
        #expect(tracker.progress == 0.0)
    }

    @Test("Advance by chunk")
    func advanceByChunk() {
        let tracker = ASPWriteProgressTracker(totalSize: 1000)
        let updated = tracker.advancedBy(200)

        #expect(updated.bytesSent == 200)
        #expect(updated.chunksSent == 1)
        #expect(updated.remaining == 800)
        #expect(updated.progress == 0.2)
    }

    @Test("Multiple advances")
    func multipleAdvances() {
        var tracker = ASPWriteProgressTracker(totalSize: 1000)
        tracker = tracker.advancedBy(200)
        tracker = tracker.advancedBy(300)
        tracker = tracker.advancedBy(500)

        #expect(tracker.bytesSent == 1000)
        #expect(tracker.chunksSent == 3)
        #expect(tracker.isComplete == true)
        #expect(tracker.remaining == 0)
        #expect(tracker.progress == 1.0)
    }

    @Test("Zero total size")
    func zeroTotalSize() {
        let tracker = ASPWriteProgressTracker(totalSize: 0)

        #expect(tracker.isComplete == true)
        #expect(tracker.remaining == 0)
        #expect(tracker.progress == 1.0)
    }

    @Test("Next chunk returns valid result")
    func nextChunkReturnsValidResult() {
        let tracker = ASPWriteProgressTracker(totalSize: 1000)
        let chunk = tracker.nextChunk(requestedBufferSize: 200)

        #expect(chunk != nil)
        #expect(chunk?.startOffset == 0)
        #expect(chunk?.endOffset == 200)
    }

    @Test("Next chunk after advancing")
    func nextChunkAfterAdvancing() {
        var tracker = ASPWriteProgressTracker(totalSize: 1000)
        tracker = tracker.advancedBy(200)
        let chunk = tracker.nextChunk(requestedBufferSize: 200)

        #expect(chunk != nil)
        #expect(chunk?.startOffset == 200)
        #expect(chunk?.endOffset == 400)
    }

    @Test("Next chunk when complete")
    func nextChunkWhenComplete() {
        var tracker = ASPWriteProgressTracker(totalSize: 500)
        tracker = tracker.advancedBy(500)
        let chunk = tracker.nextChunk(requestedBufferSize: 200)

        #expect(chunk == nil)
    }

    @Test("Immutability - original not modified")
    func immutabilityOriginalNotModified() {
        let original = ASPWriteProgressTracker(totalSize: 1000)
        _ = original.advancedBy(200)

        #expect(original.bytesSent == 0)
        #expect(original.chunksSent == 0)
    }

    @Test("Progress at half")
    func progressAtHalf() {
        var tracker = ASPWriteProgressTracker(totalSize: 1000)
        tracker = tracker.advancedBy(500)

        #expect(tracker.progress == 0.5)
    }

    @Test("Progress capped at 1.0")
    func progressCappedAt1() {
        var tracker = ASPWriteProgressTracker(totalSize: 100)
        tracker = tracker.advancedBy(150)  // Over-sent

        #expect(tracker.progress == 1.0)
    }

    @Test("Equatable")
    func equatable() {
        let tracker1 = ASPWriteProgressTracker(totalSize: 1000)
        let tracker2 = ASPWriteProgressTracker(totalSize: 1000)
        let tracker3 = ASPWriteProgressTracker(totalSize: 500)

        #expect(tracker1 == tracker2)
        #expect(tracker1 != tracker3)
    }

    @Test("Equatable after same advances")
    func equatableAfterSameAdvances() {
        var tracker1 = ASPWriteProgressTracker(totalSize: 1000)
        var tracker2 = ASPWriteProgressTracker(totalSize: 1000)

        tracker1 = tracker1.advancedBy(200)
        tracker2 = tracker2.advancedBy(200)

        #expect(tracker1 == tracker2)
    }

    @Test("Equatable after different advances")
    func equatableAfterDifferentAdvances() {
        var tracker1 = ASPWriteProgressTracker(totalSize: 1000)
        var tracker2 = ASPWriteProgressTracker(totalSize: 1000)

        tracker1 = tracker1.advancedBy(200)
        tracker2 = tracker2.advancedBy(300)

        #expect(tracker1 != tracker2)
    }

    // MARK: - Full Write Simulation

    @Test("Simulate full write flow")
    func simulateFullWriteFlow() {
        var tracker = ASPWriteProgressTracker(totalSize: 1500)
        var chunks: [ASPWriteChunkCalculator.ChunkResult] = []

        // Simulate WriteContinue loop
        while !tracker.isComplete {
            guard let chunk = tracker.nextChunk(requestedBufferSize: 578) else {
                break
            }
            chunks.append(chunk)
            tracker = tracker.advancedBy(chunk.chunkSize)
        }

        // Should have taken 3 chunks: 578 + 578 + 344 = 1500
        #expect(chunks.count == 3)
        #expect(chunks[0].chunkSize == 578)
        #expect(chunks[1].chunkSize == 578)
        #expect(chunks[2].chunkSize == 344)
        #expect(chunks[2].isFinal == true)
        #expect(tracker.isComplete == true)
    }
}

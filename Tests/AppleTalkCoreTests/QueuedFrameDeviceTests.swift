// QueuedFrameDeviceTests.swift
// AppleTalkCoreTests

import Foundation
import Testing
@testable import AppleTalkCore

@Suite struct QueuedFrameDeviceTests {
    @Test func dropsOldestPastCapacity() throws {
        let device = QueuedFrameDevice(capacity: 3) { _ in }
        for byte in UInt8(1)...5 { device.deliver(Data([byte])) }
        #expect(try device.readFrames() == [Data([3]), Data([4]), Data([5])])
        #expect(device.droppedFrames == 2)
    }

    @Test func parkedReaderWakesOnDelivery() async throws {
        let device = QueuedFrameDevice { _ in }
        async let woke = device.waitForFrames(until: nil)
        try await Task.sleep(for: .milliseconds(20))
        device.deliver(Data([7]))
        #expect(try await woke)
        #expect(try device.readFrames() == [Data([7])])
    }

    @Test func waitEndsAtDeadline() async throws {
        let device = QueuedFrameDevice { _ in }
        let start = ContinuousClock.now
        #expect(try await device.waitForFrames(until: start + .milliseconds(50)))
        #expect(ContinuousClock.now - start >= .milliseconds(50))
        #expect(try device.readFrames().isEmpty)
    }

    @Test func closeFailsWaitingReaders() async throws {
        let device = QueuedFrameDevice { _ in }
        let waiter = Task { try await device.waitForFrames(until: nil) }
        try await Task.sleep(for: .milliseconds(20))
        device.close()
        await #expect(throws: AppleTalkIOError.deviceClosed) { try await waiter.value }
    }
}

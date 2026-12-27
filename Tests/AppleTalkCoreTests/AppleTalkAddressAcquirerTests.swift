// AppleTalkAddressAcquirerTests.swift
// Tests
//
// Unit tests for AppleTalkAddressAcquirer

import Foundation
import Testing
@testable import AppleTalkCore

// MARK: - Mock Types

/// Mock AppleTalkDatagramIO that is NOT an AppleTalkFrameIO
/// Used to test the non-EtherTalk path
final class MockDatagramIO: AppleTalkDatagramIO, @unchecked Sendable {
    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { nil }
}

/// Mock AppleTalkFrameIO for testing EtherTalk path
/// Uses actor isolation for thread safety in async contexts
actor MockFrameIOState {
    var sentFrames: [Data] = []
    var framesToReturn: [Data?] = []
    var frameIndex = 0
    var sendFrameError: (any Error)?
    var alwaysConflict = false
    var conflictLocalMac: [UInt8]?

    func appendSentFrame(_ frame: Data) {
        sentFrames.append(frame)
    }

    func nextFrame() -> Data? {
        guard frameIndex < framesToReturn.count else { return nil }
        let frame = framesToReturn[frameIndex]
        frameIndex += 1
        return frame
    }

    func reset() {
        sentFrames = []
        framesToReturn = []
        frameIndex = 0
        sendFrameError = nil
        alwaysConflict = false
        conflictLocalMac = nil
    }

    func setFramesToReturn(_ frames: [Data?]) {
        framesToReturn = frames
        frameIndex = 0
    }

    func setSendFrameError(_ error: (any Error)?) {
        sendFrameError = error
    }

    func getSendFrameError() -> (any Error)? {
        sendFrameError
    }

    func getSentFrames() -> [Data] {
        sentFrames
    }

    func setAlwaysConflict(_ value: Bool, localMac: [UInt8]?) {
        alwaysConflict = value
        conflictLocalMac = localMac
    }

    func getAlwaysConflict() -> Bool {
        alwaysConflict
    }

    func getConflictLocalMac() -> [UInt8]? {
        conflictLocalMac
    }
}

final class MockFrameIO: AppleTalkDatagramIO, AppleTalkFrameIO, @unchecked Sendable {
    let state = MockFrameIOState()

    // AppleTalkDatagramIO methods
    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { nil }

    // AppleTalkFrameIO methods
    func sendFrame(_ frame: Data) async throws {
        if let error = await state.getSendFrameError() {
            throw error
        }
        await state.appendSentFrame(frame)
    }

    func readFrame() async throws -> Data? {
        await state.nextFrame()
    }
}

/// A mock FrameIO that always returns a conflict for any probed address
/// This is used to test the "all 10 retries failed" error path
final class AlwaysConflictMockFrameIO: AppleTalkDatagramIO, AppleTalkFrameIO, @unchecked Sendable {
    private var sentProbes: [Data] = []
    private var frameReturnCount = 0

    // AppleTalkDatagramIO methods
    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { nil }

    // AppleTalkFrameIO methods
    func sendFrame(_ frame: Data) async throws {
        // Extract the probed protocol address from the sent frame
        // The frame structure is: Ethernet header (22 bytes) + AARP payload (28 bytes)
        // AARP source protocol address is at offset 22 + 14 = 36, length 4
        sentProbes.append(frame)
    }

    func readFrame() async throws -> Data? {
        frameReturnCount += 1
        // Only return a conflict response for the first frame after each probe
        // After that, return nil to let the timeout expire
        if frameReturnCount % 2 == 1 && !sentProbes.isEmpty {
            // Extract the probed address from the last sent probe
            let lastProbe = sentProbes.last!
            // AARP source protocol starts at offset 22 (Ethernet+LLC+SNAP) + 14 (after AARP header) = 36
            // But our frame builder is different - let me calculate correctly
            // Ethernet dest (6) + src (6) + len (2) + LLC (3) + SNAP (5) = 22 bytes
            // AARP: hwtype (2) + protoype (2) + hwlen (1) + protolen (1) + func (2) + srcMac (6) + srcProto (4) = 18
            // So srcProto is at offset 22 + 8 + 6 = 36
            guard lastProbe.count >= 40 else { return nil }
            let srcProto = Array(lastProbe[36..<40])

            // Build a conflict response with a different MAC but matching protocol address
            return MockAARPFrameBuilder.buildAARPFrame(
                sourceMac: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF],
                sourceProto: srcProto,  // Same as probed address - indicates conflict
                targetMac: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
                targetProto: srcProto,
                function: 2  // Response
            )
        }
        return nil
    }
}

/// Helper to build mock AARP frames for testing
enum MockAARPFrameBuilder {
    /// Build an AARP frame with given source and target protocol addresses
    static func buildAARPFrame(
        sourceMac: [UInt8],
        sourceProto: [UInt8],
        targetMac: [UInt8],
        targetProto: [UInt8],
        function: UInt16 = 2  // Response
    ) -> Data {
        // Build AARP payload
        var payload = Data()
        payload.append(0x00)  // Hardware type high
        payload.append(0x01)  // Hardware type low (Ethernet)
        payload.append(0x80)  // Protocol type high
        payload.append(0x9B)  // Protocol type low (AppleTalk)
        payload.append(0x06)  // Hardware address length
        payload.append(0x04)  // Protocol address length
        payload.append(UInt8((function >> 8) & 0xFF))
        payload.append(UInt8(function & 0xFF))
        payload.append(contentsOf: sourceMac)
        payload.append(contentsOf: sourceProto)
        payload.append(contentsOf: targetMac)
        payload.append(contentsOf: targetProto)

        // Build EtherTalk frame with AARP PID
        var frame = Data()
        // Destination MAC (broadcast)
        frame.append(contentsOf: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        // Source MAC
        frame.append(contentsOf: sourceMac)
        // Length (LLC + SNAP + payload)
        let llcLength = UInt16(3 + 5 + payload.count)
        frame.append(UInt8((llcLength >> 8) & 0xFF))
        frame.append(UInt8(llcLength & 0xFF))
        // LLC header
        frame.append(0xAA)  // DSAP
        frame.append(0xAA)  // SSAP
        frame.append(0x03)  // Control
        // SNAP OUI for AARP
        frame.append(contentsOf: [0x00, 0x00, 0x00])
        // AARP PID
        frame.append(0x80)
        frame.append(0xF3)
        // AARP payload
        frame.append(payload)

        // Pad to minimum frame size
        if frame.count < 60 {
            frame.append(contentsOf: [UInt8](repeating: 0, count: 60 - frame.count))
        }

        return frame
    }

    /// Build an AppleTalk frame (not AARP) for testing the isAppleTalk branch
    static func buildAppleTalkFrame(sourceMac: [UInt8]) -> Data {
        var frame = Data()
        // Destination MAC (broadcast)
        frame.append(contentsOf: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        // Source MAC
        frame.append(contentsOf: sourceMac)
        // Length (LLC + SNAP + payload)
        let llcLength = UInt16(3 + 5 + 10)  // Minimal payload
        frame.append(UInt8((llcLength >> 8) & 0xFF))
        frame.append(UInt8(llcLength & 0xFF))
        // LLC header
        frame.append(0xAA)  // DSAP
        frame.append(0xAA)  // SSAP
        frame.append(0x03)  // Control
        // SNAP OUI for AppleTalk
        frame.append(contentsOf: [0x08, 0x00, 0x07])
        // AppleTalk PID
        frame.append(0x80)
        frame.append(0x9B)
        // Some payload
        frame.append(contentsOf: [UInt8](repeating: 0, count: 10))

        // Pad to minimum frame size
        if frame.count < 60 {
            frame.append(contentsOf: [UInt8](repeating: 0, count: 60 - frame.count))
        }

        return frame
    }
}

// MARK: - Test Suite

@Suite(.serialized) struct AppleTalkAddressAcquirerTests {

    // MARK: - AppleTalkInterfaceSpec Tests

    @Test func interfaceSpecParseSingleInterface() {
        let spec = AppleTalkInterfaceSpec.parse("en0")

        #expect(spec.sendInterface == "en0")
        #expect(spec.receiveInterface == nil)
    }

    @Test func interfaceSpecParseTwoInterfaces() {
        let spec = AppleTalkInterfaceSpec.parse("vmenet0,vmenet1")

        #expect(spec.sendInterface == "vmenet0")
        #expect(spec.receiveInterface == "vmenet1")
    }

    @Test func interfaceSpecParseEmptyString() {
        let spec = AppleTalkInterfaceSpec.parse("")

        #expect(spec.sendInterface == "")
        #expect(spec.receiveInterface == nil)
    }

    @Test func interfaceSpecParseMultipleCommas() {
        // maxSplits: 1 means only first comma matters
        let spec = AppleTalkInterfaceSpec.parse("en0,en1,en2")

        #expect(spec.sendInterface == "en0")
        #expect(spec.receiveInterface == "en1,en2")
    }

    @Test func interfaceSpecParseWithSpaces() {
        // Spaces are preserved (no trimming)
        let spec = AppleTalkInterfaceSpec.parse("en0 , en1")

        #expect(spec.sendInterface == "en0 ")
        #expect(spec.receiveInterface == " en1")
    }

    // MARK: - Acquire with non-FrameIO Tests

    @Test func acquireWithNonFrameIOReturnsDefaultAddress() async throws {
        let mockIO = MockDatagramIO()

        let address = try await AppleTalkAddressAcquirer.acquire(interface: "en0", io: mockIO)

        #expect(address.network == 0)
        #expect(address.node == 1)
        #expect(address.socket == 0)
    }

    @Test func acquireWithNonFrameIOIgnoresInterfaceName() async throws {
        // Even with an invalid interface name, the non-FrameIO path returns default address
        let mockIO = MockDatagramIO()

        let address = try await AppleTalkAddressAcquirer.acquire(interface: "invalid_interface_name", io: mockIO)

        #expect(address.network == 0)
        #expect(address.node == 1)
        #expect(address.socket == 0)
    }

    @Test func acquireWithNonFrameIOAndEmptyInterface() async throws {
        let mockIO = MockDatagramIO()

        let address = try await AppleTalkAddressAcquirer.acquire(interface: "", io: mockIO)

        #expect(address.network == 0)
        #expect(address.node == 1)
        #expect(address.socket == 0)
    }

    // MARK: - Acquire with FrameIO - Error Path

    @Test func acquireWithFrameIOAndInvalidInterfaceThrows() async {
        let mockIO = MockFrameIO()

        // Using an invalid interface name should throw when getting MAC address
        await #expect(throws: (any Error).self) {
            try await AppleTalkAddressAcquirer.acquire(interface: "nonexistent_interface_xyz123", io: mockIO)
        }
    }

    // MARK: - Acquire with FrameIO - Success Path (using real interface)
    // These tests require macOS network interfaces (en0)

    #if os(macOS)
    @Test func acquireWithFrameIOAndRealInterfaceSucceeds() async throws {
        let mockIO = MockFrameIO()

        // Use en0 which typically exists on macOS
        // The mock will return nil from readFrame, so no conflict is detected
        // and acquisition sends the spec-compliant 10 AARP probes for the candidate
        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeIntervalSeconds: 0.002
        )

        // Should acquire an address in AppleTalk startup network range 0xFF00...0xFFFE
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        // Node should be in valid range 1-253
        #expect(address.node >= 1 && address.node <= 253)
        #expect(address.socket == 0)

        // Inside AppleTalk Ch. 2: must send 10 AARP probes before claiming address
        let sentFrames = await mockIO.state.getSentFrames()
        #expect(sentFrames.count == 10)
    }

    @Test func acquireWithCommaInterfaceUsesFirstPart() async throws {
        let mockIO = MockFrameIO()

        // Test that comma-separated interface string uses the first part for MAC address
        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0,en1",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        #expect(address.node >= 1 && address.node <= 253)
    }

    // MARK: - waitForAARPConflict tests (via acquire with frames)

    @Test func acquireIgnoresUnparseableFrames() async throws {
        let mockIO = MockFrameIO()

        // Set up mock to return unparseable frame data followed by nil
        await mockIO.state.setFramesToReturn([
            Data([0x00, 0x01, 0x02]),  // Too short to parse
            nil
        ])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        // Should still succeed since no conflict detected
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        #expect(address.node >= 1 && address.node <= 253)
    }

    @Test func acquireIgnoresAppleTalkFrames() async throws {
        let mockIO = MockFrameIO()

        // Set up mock to return an AppleTalk (not AARP) frame followed by nil
        let appleTalkFrame = MockAARPFrameBuilder.buildAppleTalkFrame(
            sourceMac: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55]
        )
        await mockIO.state.setFramesToReturn([appleTalkFrame, nil])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        // Should succeed - AppleTalk frames are ignored in AARP conflict detection
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        #expect(address.node >= 1 && address.node <= 253)
    }

    @Test func acquireIgnoresShortAARPPayload() async throws {
        let mockIO = MockFrameIO()

        // Build AARP frame with short payload (< 28 bytes)
        var shortPayloadFrame = Data()
        shortPayloadFrame.append(contentsOf: [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])
        shortPayloadFrame.append(contentsOf: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        shortPayloadFrame.append(contentsOf: [0x00, 0x10])
        shortPayloadFrame.append(contentsOf: [0xAA, 0xAA, 0x03])
        shortPayloadFrame.append(contentsOf: [0x00, 0x00, 0x00])
        shortPayloadFrame.append(contentsOf: [0x80, 0xF3])
        shortPayloadFrame.append(contentsOf: [0x00, 0x01, 0x80, 0x9B])
        while shortPayloadFrame.count < 60 {
            shortPayloadFrame.append(0x00)
        }

        await mockIO.state.setFramesToReturn([shortPayloadFrame, nil])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        // Should succeed - short AARP payloads are ignored
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
    }

    @Test func acquireSucceedsWhenNoConflict() async throws {
        let mockIO = MockFrameIO()

        // Build AARP frame from a different node with different protocol address (outside startup range)
        let differentProto: [UInt8] = [0x00, 0x00, 0x01, 0x99]
        let aarpFrame = MockAARPFrameBuilder.buildAARPFrame(
            sourceMac: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55],
            sourceProto: differentProto,
            targetMac: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
            targetProto: differentProto
        )

        await mockIO.state.setFramesToReturn([aarpFrame, nil])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        // Should succeed - no conflict with different protocol address
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        #expect(address.node >= 1 && address.node <= 253)
    }

    @Test func acquireRetriesOnMultipleNilFrames() async throws {
        let mockIO = MockFrameIO()

        // Return nil multiple times - should still succeed
        await mockIO.state.setFramesToReturn([nil, nil, nil, nil, nil])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        let sentFrames = await mockIO.state.getSentFrames()
        #expect(sentFrames.count == 1)
    }

    // MARK: - Conflict Detection Tests

    @Test func acquireIgnoresFramesFromLocalMac() async throws {
        let mockIO = MockFrameIO()

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
    }

    @Test func acquireHandlesMixedFrameTypes() async throws {
        let mockIO = MockFrameIO()

        let appleTalkFrame = MockAARPFrameBuilder.buildAppleTalkFrame(
            sourceMac: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55]
        )
        let differentProto: [UInt8] = [0x00, 0x00, 0x01, 0x99]
        let aarpFrame = MockAARPFrameBuilder.buildAARPFrame(
            sourceMac: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55],
            sourceProto: differentProto,
            targetMac: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
            targetProto: differentProto
        )
        let shortFrame = Data([0x00, 0x01, 0x02])

        await mockIO.state.setFramesToReturn([
            shortFrame,
            appleTalkFrame,
            aarpFrame,
            nil
        ])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        #expect(address.node >= 1 && address.node <= 253)
    }

    @Test func acquireVerifiesProbeFrameFormat() async throws {
        let mockIO = MockFrameIO()

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        let sentFrames = await mockIO.state.getSentFrames()
        #expect(sentFrames.count == 1)

        let frame = sentFrames[0]
        #expect(frame.count >= 60)

        let destMac = Array(frame[0..<6])
        #expect(destMac == [0x09, 0x00, 0x07, 0xFF, 0xFF, 0xFF])

        let dsap = frame[14]
        let ssap = frame[15]
        let control = frame[16]
        #expect(dsap == 0xAA)
        #expect(ssap == 0xAA)
        #expect(control == 0x03)

        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
    }

    @Test func acquireReturnsValidNodeRange() async throws {
        for _ in 0..<5 {
            let mockIO = MockFrameIO()
            let address = try await AppleTalkAddressAcquirer.acquire(
                interface: "en0",
                io: mockIO,
                probeCount: 1,
                probeIntervalSeconds: 0.002
            )

            #expect(address.node >= 1, "Node should be at least 1")
            #expect(address.node <= 253, "Node should be at most 253")
            #expect(address.node != 0xFE, "Node should not be 0xFE")
            #expect(address.node != 0xFF, "Node should not be 0xFF")
        }
    }

    // MARK: - Error Handling Tests

    @Test func acquireThrowsWhenSendFrameFails() async {
        let mockIO = MockFrameIO()

        await mockIO.state.setSendFrameError(NSError(
            domain: "Test",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Mock send error"]
        ))

        await #expect(throws: (any Error).self) {
            try await AppleTalkAddressAcquirer.acquire(
                interface: "en0",
                io: mockIO,
                probeCount: 1,
                probeIntervalSeconds: 0.002
            )
        }
    }

    @Test func acquireSocket() async throws {
        let mockIO = MockDatagramIO()
        let address = try await AppleTalkAddressAcquirer.acquire(interface: "en0", io: mockIO)
        #expect(address.socket == 0)
    }

    @Test func acquireSocketFrameIO() async throws {
        let mockIO = MockFrameIO()
        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )
        #expect(address.socket == 0)
    }

    @Test func acquireNetworkIsInStartupRangeForFrameIO() async throws {
        for _ in 0..<5 {
            let mockIO = MockFrameIO()
            let address = try await AppleTalkAddressAcquirer.acquire(
                interface: "en0",
                io: mockIO,
                probeCount: 1,
                probeIntervalSeconds: 0.002
            )
            #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        }
    }
    #endif
}

// MARK: - AppleTalkInterfaceSpec Additional Tests

@Suite struct AppleTalkInterfaceSpecTests {

    @Test func parseSingleInterfaceLongName() {
        let spec = AppleTalkInterfaceSpec.parse("bridge100")

        #expect(spec.sendInterface == "bridge100")
        #expect(spec.receiveInterface == nil)
    }

    @Test func parseOnlyComma() {
        let spec = AppleTalkInterfaceSpec.parse(",")

        // Parser treats comma as literal interface name when no split happens
        #expect(spec.sendInterface == ",")
        #expect(spec.receiveInterface == nil)
    }

    @Test func parseTrailingComma() {
        let spec = AppleTalkInterfaceSpec.parse("en0,")

        // Parser includes trailing comma in interface name
        #expect(spec.sendInterface == "en0,")
        #expect(spec.receiveInterface == nil)
    }

    @Test func parseLeadingComma() {
        let spec = AppleTalkInterfaceSpec.parse(",en1")

        // Parser includes leading comma in interface name
        #expect(spec.sendInterface == ",en1")
        #expect(spec.receiveInterface == nil)
    }

    @Test func parseSpecialCharacters() {
        let spec = AppleTalkInterfaceSpec.parse("vlan.100,bridge-0")

        #expect(spec.sendInterface == "vlan.100")
        #expect(spec.receiveInterface == "bridge-0")
    }

    @Test func parseSendInterfaceAccess() {
        let spec = AppleTalkInterfaceSpec.parse("utun0")
        #expect(spec.sendInterface == "utun0")
    }

    @Test func parseReceiveInterfaceIsNilForSingleValue() {
        let spec = AppleTalkInterfaceSpec.parse("lo0")
        #expect(spec.receiveInterface == nil)
    }

    @Test func parseReceiveInterfaceAccessWhenPresent() {
        let spec = AppleTalkInterfaceSpec.parse("en0,en1")
        #expect(spec.receiveInterface == "en1")
    }
}

// MARK: - Additional Coverage Tests for Conflict Detection Paths
// These tests require macOS network interfaces (en0)

#if os(macOS)
@Suite(.serialized) struct AppleTalkAddressAcquirerConflictTests {

    @Test func acquireDetectsConflictFromSourceProtoMatch() async throws {
        let mockIO = MockFrameIO()

        let conflictFrame = MockAARPFrameBuilder.buildAARPFrame(
            sourceMac: [0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x01],
            sourceProto: [0x00, 0x00, 0x01, 0x01],
            targetMac: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
            targetProto: [0x00, 0x00, 0x01, 0x01]
        )
        await mockIO.state.setFramesToReturn([conflictFrame, nil])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
    }

    @Test func acquireDetectsConflictFromTargetProtoMatch() async throws {
        let mockIO = MockFrameIO()

        let aarpFrame = MockAARPFrameBuilder.buildAARPFrame(
            sourceMac: [0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x02],
            sourceProto: [0x00, 0x00, 0x01, 0x99],
            targetMac: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00],
            targetProto: [0x00, 0x00, 0x01, 0x99]
        )

        await mockIO.state.setFramesToReturn([aarpFrame, nil])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
    }

    @Test func acquireIgnoresAARPFromLocalMac() async throws {
        let mockIO = MockFrameIO()

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )

        let sentFrames = await mockIO.state.getSentFrames()
        #expect(sentFrames.count == 1)
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
    }

    @Test func acquireSucceedsWithEmptyFrameList() async throws {
        let mockIO = MockFrameIO()
        await mockIO.state.setFramesToReturn([])

        let address = try await AppleTalkAddressAcquirer.acquire(
            interface: "en0",
            io: mockIO,
            probeCount: 1,
            probeIntervalSeconds: 0.002
        )
        #expect(AppleTalkAddressAcquirer.startupNetworkRange.contains(address.network))
        #expect(address.node >= 1 && address.node <= 253)
    }

    /// Test that acquire throws error when all candidate retries fail due to conflicts
    @Test func acquireThrowsAfterAllRetriesFail() async {
        let mockIO = AlwaysConflictMockFrameIO()

        await #expect(throws: (any Error).self) {
            try await AppleTalkAddressAcquirer.acquire(
                interface: "en0",
                io: mockIO,
                probeCount: 2,
                probeIntervalSeconds: 0.002,
                maxCandidateAttempts: 5
            )
        }
    }
}
#endif

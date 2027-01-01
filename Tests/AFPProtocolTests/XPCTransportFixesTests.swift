// XPCTransportFixesTests.swift
// AFPProtocolTests

import Foundation
import Testing
@testable import AFPProtocol
import AppleTalkCore
import Shared

private actor MockSelfAddressingIO: AppleTalkSelfAddressingIO {
    let acquired: AppleTalkAddress
    private(set) var openedInterface: String?
    private(set) var setLocalAddressCalls: [(network: UInt16, node: UInt8)] = []
    private(set) var closed = false

    init(acquired: AppleTalkAddress) {
        self.acquired = acquired
    }

    func acquiredLocalAddress() async -> AppleTalkAddress? {
        openedInterface != nil ? acquired : nil
    }

    func open(interface: String, promiscuous: Bool) async throws {
        openedInterface = interface
    }

    func close() async {
        closed = true
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        setLocalAddressCalls.append((network, node))
    }

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {}

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {}

    func readDDP() async throws -> AppleTalkDatagram? {
        try? await Task.sleep(nanoseconds: 5_000_000)
        return nil
    }
}

@Suite struct XPCTransportFixesTests {
    @Test func appleTalkTransportPreservesSelfAddressingLocalAddress() async throws {
        let acquired = AppleTalkAddress(network: 65280, node: 173, socket: 244)
        let mockIO = MockSelfAddressingIO(acquired: acquired)
        let server = AppleTalkAddress(network: 65280, node: 200, socket: 254)

        let transport = AppleTalkTransport(
            interface: "vmenet0",
            serverSLS: server,
            localNode: 1,
            ioFactory: { mockIO }
        )

        try await transport.connect()
        let setCalls = await mockIO.setLocalAddressCalls
        let opened = await mockIO.openedInterface
        await transport.close()

        #expect(opened == "vmenet0")
        // Must NOT overwrite the helper's acquired AARP address with fallback 0.1
        #expect(setCalls.isEmpty)
        #expect(await mockIO.closed)
    }

    #if os(macOS)
    @Test func xpcDSIFrameTransportThrowsNotConnectedBeforeConnect() async {
        let transport = XPCDSIFrameTransport(host: "127.0.0.1", port: 548)

        await #expect(throws: DSIError.notConnected) {
            try await transport.send(Data([0x00]))
        }
        await #expect(throws: DSIError.notConnected) {
            _ = try await transport.recv()
        }

        // Calling disconnect when not connected is a safe no-op
        await transport.disconnect()
    }

    @Test func xpcDDPDatagramIOStateBeforeOpen() async {
        let io = XPCDDPDatagramIO(socket: 244)
        #expect(await io.acquiredLocalAddress() == nil)

        do {
            try await io.sendDDP(
                destination: AppleTalkAddress(network: 0, node: 2, socket: 254),
                sourceSocket: 244,
                protocolType: 3,
                payload: Data([0x01])
            )
            Issue.record("Expected sendDDP to throw before open()")
        } catch let error as XPCError {
            #expect(error == .connectionInvalidated)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        await io.close()
    }

    @Test func xpcDDPPacketPreservesLinkSourceAndDecodesLegacyPayloads() throws {
        let mac = Data([0x00, 0x05, 0x02, 0xAA, 0xBB, 0xCC])
        let withMAC = XPCDDPPacket(
            sourceNetwork: 65280,
            sourceNode: 42,
            sourceSocket: 130,
            ddpType: 3,
            data: Data([0x40, 0x04]),
            linkSource: mac
        )
        let archivedWithMAC = try NSKeyedArchiver.archivedData(withRootObject: withMAC, requiringSecureCoding: true)
        let unarchivedWithMAC = try #require(
            try NSKeyedUnarchiver.unarchivedObject(ofClass: XPCDDPPacket.self, from: archivedWithMAC)
        )
        #expect(unarchivedWithMAC.sourceNetwork == 65280)
        #expect(unarchivedWithMAC.sourceNode == 42)
        #expect(unarchivedWithMAC.sourceSocket == 130)
        #expect(unarchivedWithMAC.ddpType == 3)
        #expect(unarchivedWithMAC.data == Data([0x40, 0x04]))
        #expect(unarchivedWithMAC.linkSource == mac)

        // Legacy packets without linkSource still decode cleanly with linkSource == nil.
        let withoutMAC = XPCDDPPacket(
            sourceNetwork: 65280,
            sourceNode: 42,
            sourceSocket: 130,
            ddpType: 3,
            data: Data([0x40, 0x04])
        )
        let archivedLegacy = try NSKeyedArchiver.archivedData(withRootObject: withoutMAC, requiringSecureCoding: true)
        let unarchivedLegacy = try #require(
            try NSKeyedUnarchiver.unarchivedObject(ofClass: XPCDDPPacket.self, from: archivedLegacy)
        )
        #expect(unarchivedLegacy.linkSource == nil)
    }
    #endif
}

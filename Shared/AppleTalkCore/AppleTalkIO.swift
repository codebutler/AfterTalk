import Foundation

public protocol AppleTalkDatagramIO: Sendable {
    func open(interface: String, promiscuous: Bool) async throws
    func close() async
    func setLocalAddress(network: UInt16, node: UInt8) async throws
    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws
    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws
    func readDDP() async throws -> AppleTalkDatagram?
}

public protocol AppleTalkFrameIO: Sendable {
    func sendFrame(_ frame: Data) async throws
    func readFrame() async throws -> Data?
}

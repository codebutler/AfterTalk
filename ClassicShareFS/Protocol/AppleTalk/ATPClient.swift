import Foundation
import AppleTalkCore

struct ATPResponse {
    let userBytes: UInt32
    let payload: Data
}

actor ATPClient {
    private let helper: AppleTalkDatagramIO
    private let sourceSocket: UInt8
    private var nextTransactionID: UInt16
    private var knownServerNode: UInt8 = 0  // Store the server node for sending responses

    init(helper: AppleTalkDatagramIO, sourceSocket: UInt8) {
        self.helper = helper
        self.sourceSocket = sourceSocket
        // Start with random TID to avoid conflicts with cached responses from previous connections
        self.nextTransactionID = UInt16.random(in: 1...65535)
    }

    func sendRequest(
        destination: AppleTalkAddress,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true,
        timeoutSeconds: Double = 10.0,
        retries: Int = 3
    ) async throws -> ATPResponse {
        // Remember the server node for responding to incoming requests
        if destination.node != 0 {
            knownServerNode = destination.node
        }

        let transactionID = nextTransaction()
        let header = buildHeader(
            control: ATPConstants.requestControl(exactlyOnce: exactlyOnce),
            bitmapOrSeq: ATPConstants.bitmapAll,
            transactionID: transactionID,
            userBytes: userBytes
        )
        var packet = Data()
        packet.append(header)
        packet.append(payload)

        // Retry loop with exponential backoff
        let retryInterval = timeoutSeconds / Double(retries + 1)
        for attempt in 0...retries {
            print("ATP: sending TID=0x\(String(transactionID, radix: 16)) to \(destination.node).\(destination.socket) (attempt \(attempt + 1))")
            try await helper.sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: ATPConstants.protocolType, payload: packet)

            if let response = try await waitForResponseWithTimeout(transactionID: transactionID, timeoutSeconds: retryInterval) {
                return response
            }
        }
        throw AFPError.protocolError("ATP response timeout after \(retries + 1) attempts.")
    }

    private func waitForResponseWithTimeout(transactionID: UInt16, timeoutSeconds: Double) async throws -> ATPResponse? {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var responses: [UInt8: Data] = [:]
        var userBytes: UInt32?
        var sawEOM = false
        print("ATP: waiting for TID 0x\(String(transactionID, radix: 16)) (timeout: \(timeoutSeconds)s)")
        while Date() < deadline {
            if let datagram = try await helper.readDDP() {
                print("ATP: got DDP type=\(datagram.protocolType) from \(datagram.sourceSocket) to \(datagram.destinationSocket)")
                guard datagram.protocolType == ATPConstants.protocolType else {
                    continue
                }
                if datagram.payload.count >= ATPConstants.headerSize {
                    let control = datagram.payload[0]
                    let rxTID = UInt16(datagram.payload[2]) << 8 | UInt16(datagram.payload[3])
                    let ctrlType = (control & 0xC0) == 0x80 ? "RESP" : ((control & 0xC0) == 0x40 ? "REQ" : "???")
                    print("ATP: \(ctrlType) TID=0x\(String(rxTID, radix: 16)), looking for 0x\(String(transactionID, radix: 16))")

                    // Handle incoming requests (tickle) while waiting for our response
                    if (control & ATPConstants.controlMask) == ATPConstants.requestControl {
                        let reqUserBytes = UInt32(datagram.payload[4]) << 24 | UInt32(datagram.payload[5]) << 16 | UInt32(datagram.payload[6]) << 8 | UInt32(datagram.payload[7])
                        let function = UInt8(reqUserBytes >> 24)

                        // ASP Tickle (function 5) - respond to keep session alive
                        if function == 5 {
                            // Use knownServerNode if datagram's source node is 0 (Classic Mac doesn't set srcNode in RHA)
                            let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : knownServerNode
                            print("ATP: responding to ASP Tickle TID=0x\(String(rxTID, radix: 16)) to node \(destNode)")
                            let destination = AppleTalkAddress(network: datagram.sourceNet, node: destNode, socket: datagram.sourceSocket)
                            try await sendResponse(destination: destination, transactionID: rxTID, userBytes: reqUserBytes, payload: Data(), endOfMessage: true)
                        }
                        continue
                    }
                }
                if let response = parseResponse(datagram.payload, transactionID: transactionID) {
                    responses[response.sequence] = response.payload
                    if userBytes == nil {
                        userBytes = response.userBytes
                    }
                    if response.isEndOfMessage {
                        sawEOM = true
                    }
                    // Return immediately if EOM set, or if we got sequence 0 (single-packet response)
                    // Classic Mac often doesn't set EOM for simple responses
                    if sawEOM || response.sequence == 0 {
                        let assembled = responses.keys.sorted().compactMap { responses[$0] }
                        let payload = assembled.reduce(Data(), +)
                        return ATPResponse(userBytes: userBytes ?? 0, payload: payload)
                    }
                }
            } else {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        return nil  // Timeout, return nil to allow retry
    }

    func sendRequestWithoutWait(
        destination: AppleTalkAddress,
        userBytes: UInt32,
        payload: Data,
        exactlyOnce: Bool = true
    ) async throws -> UInt16 {
        let transactionID = nextTransaction()
        print("ATP: sending TID=0x\(String(transactionID, radix: 16)) to \(destination.node).\(destination.socket)")
        let header = buildHeader(
            control: ATPConstants.requestControl(exactlyOnce: exactlyOnce),
            bitmapOrSeq: ATPConstants.bitmapAll,
            transactionID: transactionID,
            userBytes: userBytes
        )
        var packet = Data()
        packet.append(header)
        packet.append(payload)

        try await helper.sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: ATPConstants.protocolType, payload: packet)
        return transactionID
    }


    nonisolated func parseHeader(_ data: Data) -> ATPHeader? {
        guard data.count >= ATPConstants.headerSize else { return nil }
        let control = data[0]
        let bitmapOrSeq = data[1]
        let tid = UInt16(data[2]) << 8 | UInt16(data[3])
        let userBytes = UInt32(data[4]) << 24 | UInt32(data[5]) << 16 | UInt32(data[6]) << 8 | UInt32(data[7])
        let payload = data.subdata(in: 8..<data.count)
        return ATPHeader(control: control, bitmapOrSeq: bitmapOrSeq, transactionID: tid, userBytes: userBytes, payload: payload)
    }

    private func parseResponse(_ data: Data, transactionID: UInt16) -> ATPParsedResponse? {
        guard data.count >= ATPConstants.headerSize else { return nil }
        let control = data[0]
        guard (control & ATPConstants.controlMask) == ATPConstants.responseControl else { return nil }
        let isEOM = (control & ATPConstants.endOfMessageBit) != 0
        let tid = UInt16(data[2]) << 8 | UInt16(data[3])
        guard tid == transactionID else { return nil }
        let sequence = data[1]
        let userBytes = UInt32(data[4]) << 24 | UInt32(data[5]) << 16 | UInt32(data[6]) << 8 | UInt32(data[7])
        let payload = data.subdata(in: 8..<data.count)
        return ATPParsedResponse(sequence: sequence, userBytes: userBytes, payload: payload, isEndOfMessage: isEOM)
    }

    func sendResponse(
        destination: AppleTalkAddress,
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data,
        endOfMessage: Bool = true
    ) async throws {
        var control = ATPConstants.responseControl
        if endOfMessage {
            control |= ATPConstants.endOfMessageBit
        }
        let header = buildHeader(control: control, bitmapOrSeq: 0, transactionID: transactionID, userBytes: userBytes)
        var packet = Data()
        packet.append(header)
        packet.append(payload)
        try await helper.sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: ATPConstants.protocolType, payload: packet)
    }

    private func buildHeader(control: UInt8, bitmapOrSeq: UInt8, transactionID: UInt16, userBytes: UInt32) -> Data {
        var header = Data(capacity: ATPConstants.headerSize)
        header.append(control)
        header.append(bitmapOrSeq)
        header.append(UInt8((transactionID >> 8) & 0xFF))
        header.append(UInt8(transactionID & 0xFF))
        header.append(UInt8((userBytes >> 24) & 0xFF))
        header.append(UInt8((userBytes >> 16) & 0xFF))
        header.append(UInt8((userBytes >> 8) & 0xFF))
        header.append(UInt8(userBytes & 0xFF))
        return header
    }

    private func nextTransaction() -> UInt16 {
        let tid = nextTransactionID
        nextTransactionID &+= 1
        if nextTransactionID == 0 {
            nextTransactionID = 1
        }
        return tid
    }
}

enum ATPConstants {
    static let protocolType: UInt8 = 0x03
    static let headerSize = 8
    static let requestControl: UInt8 = 0x40
    static let responseControl: UInt8 = 0x80
    static let controlMask: UInt8 = 0xC0
    static let exactlyOnceBit: UInt8 = 0x20
    static let endOfMessageBit: UInt8 = 0x10
    static let bitmapAll: UInt8 = 0xFF

    static func requestControl(exactlyOnce: Bool) -> UInt8 {
        requestControl | (exactlyOnce ? exactlyOnceBit : 0)
    }
}

struct ATPParsedResponse {
    let sequence: UInt8
    let userBytes: UInt32
    let payload: Data
    let isEndOfMessage: Bool
}

struct ATPHeader {
    let control: UInt8
    let bitmapOrSeq: UInt8
    let transactionID: UInt16
    let userBytes: UInt32
    let payload: Data
}

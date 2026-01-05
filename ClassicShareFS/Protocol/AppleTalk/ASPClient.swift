import Foundation
import AppleTalkCore

struct ASPCommandResponse {
    let resultCode: UInt32
    let payload: Data
}

struct ASPWriteResponse {
    let resultCode: UInt32
    let payload: Data
}

actor ASPClient {
    private let helper: AppleTalkDatagramIO
    private let atpClient: ATPClient
    private let sourceSocket: UInt8
    private let serverSLS: AppleTalkAddress
    private var serverSSS: AppleTalkAddress?
    private var sessionID: UInt8 = 0
    private var sequenceNumber: UInt16 = 0

    init(helper: AppleTalkDatagramIO, serverSLS: AppleTalkAddress, sourceSocket: UInt8) {
        self.helper = helper
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.atpClient = ATPClient(helper: helper, sourceSocket: sourceSocket)
    }

    func openSession() async throws {
        print("ASP openSession: sending to serverSLS \(serverSLS.network).\(serverSLS.node).\(serverSLS.socket)")
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: sourceSocket, version: ASPConstants.version)
        let response = try await atpClient.sendRequest(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: true)
        // Classic Mac returns: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let sss = UInt8((response.userBytes >> 24) & 0xFF)
        let sessID = UInt8((response.userBytes >> 16) & 0xFF)
        let error = UInt16(response.userBytes & 0xFFFF)
        print("ASP openSession response: userBytes=0x\(String(response.userBytes, radix: 16)), SSS=\(sss), sessID=\(sessID), error=\(error)")
        if error != 0 {
            throw AFPError.protocolError("ASP OpenSess failed: \(error)")
        }
        sessionID = sessID
        serverSSS = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: sss)
        sequenceNumber = 0
        print("ASP session opened: SSS=\(serverSSS!), sessionID=\(sessionID)")

        // TODO: SSS socket doesn't respond to ATP requests from us.
        // See Documentation/UDP_AFP_Login_Debug.md for investigation details.
    }

    func sendTickle() async throws {
        let userBytes = ASPConstants.tickleUserBytes(sessionID: sessionID)
        print("ASP sendTickle: sessionID=\(sessionID) to SLS \(serverSLS.socket)")
        // Tickle is ALO (at-least-once), not XO - use exactlyOnce: false
        // Don't wait for response - just send
        _ = try await atpClient.sendRequestWithoutWait(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false)
    }

    func closeSession() async throws {
        guard let serverSSS else { return }
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionClose, sessionID: sessionID, sequence: nextSequence())
        _ = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: Data(), exactlyOnce: false)
    }

    func getStatus() async throws -> Data {
        let userBytes = ASPConstants.getStatusUserBytes()
        let response = try await atpClient.sendRequest(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: false)
        return response.payload
    }

    func sendCommand(_ commandBlock: Data) async throws -> ASPCommandResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }
        let seq = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionCommand, sessionID: sessionID, sequence: seq)
        print("ASP sendCommand: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq), payload=\(commandBlock.count) bytes")
        print("  AFP payload: \(commandBlock.map { String(format: "%02x", $0) }.joined(separator: " "))")
        let response = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: commandBlock, exactlyOnce: true)
        print("ASP command response: resultCode=0x\(String(response.userBytes, radix: 16)), payload=\(response.payload.count) bytes")
        return ASPCommandResponse(resultCode: response.userBytes, payload: response.payload)
    }

    func sendWrite(_ commandBlock: Data, writeData: Data) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }
        let sequence = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionWrite, sessionID: sessionID, sequence: sequence)
        let requestPayload = buildWritePayload(commandBlock: commandBlock)
        let transactionID = try await atpClient.sendRequestWithoutWait(
            destination: serverSSS,
            userBytes: userBytes,
            payload: requestPayload,
            exactlyOnce: true
        )

        return try await handleWriteFlow(
            transactionID: transactionID,
            writeData: writeData,
            serverSSS: serverSSS,
            sequence: sequence
        )
    }

    private func nextSequence() -> UInt16 {
        sequenceNumber &+= 1
        if sequenceNumber == 0 {
            sequenceNumber = 1
        }
        return sequenceNumber
    }
}

enum ASPConstants {
    static let functionClose: UInt8 = 1
    static let functionCommand: UInt8 = 2
    static let functionGetStatus: UInt8 = 3
    static let functionOpen: UInt8 = 4
    static let functionTickle: UInt8 = 5
    static let functionWrite: UInt8 = 6
    static let functionWriteContinue: UInt8 = 7
    static let version: UInt16 = 0x0100

    static func openSessionUserBytes(wssSocket: UInt8, version: UInt16) -> UInt32 {
        UInt32(functionOpen) << 24 | UInt32(wssSocket) << 16 | UInt32(version)
    }

    static func commandUserBytes(function: UInt8, sessionID: UInt8, sequence: UInt16) -> UInt32 {
        UInt32(function) << 24 | UInt32(sessionID) << 16 | UInt32(sequence)
    }

    static func getStatusUserBytes() -> UInt32 {
        UInt32(functionGetStatus) << 24
    }

    static func tickleUserBytes(sessionID: UInt8) -> UInt32 {
        // Tickle format: function (1) + sessionID (1) + unused (2)
        UInt32(functionTickle) << 24 | UInt32(sessionID) << 16
    }
}

private extension ASPClient {
    func buildWritePayload(commandBlock: Data) -> Data {
        var payload = Data()
        payload.append(UInt8((commandBlock.count >> 8) & 0xFF))
        payload.append(UInt8(commandBlock.count & 0xFF))
        payload.append(commandBlock)
        return payload
    }

    func handleWriteFlow(
        transactionID: UInt16,
        writeData: Data,
        serverSSS: AppleTalkAddress,
        sequence: UInt16
    ) async throws -> ASPWriteResponse {
        let deadline = Date().addingTimeInterval(4.0)
        var offset = 0
        while Date() < deadline {
            if let datagram = try await helper.readDDP() {
                guard datagram.protocolType == ATPConstants.protocolType else { continue }
                if let header = atpClient.parseHeader(datagram.payload) {
                    let destination = AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: datagram.sourceSocket)
                    if (header.control & ATPConstants.controlMask) == ATPConstants.responseControl,
                       header.transactionID == transactionID {
                        return ASPWriteResponse(resultCode: header.userBytes, payload: header.payload)
                    }
                    if (header.control & ATPConstants.controlMask) == ATPConstants.requestControl {
                        let function = UInt8(header.userBytes >> 24)
                        let sessionID = UInt8((header.userBytes >> 16) & 0xFF)
                        let reqSequence = UInt16(header.userBytes & 0xFFFF)
                        if function == ASPConstants.functionWriteContinue,
                           sessionID == self.sessionID,
                           reqSequence == sequence {
                            let available = header.payload.count >= 2
                                ? (Int(header.payload[0]) << 8 | Int(header.payload[1]))
                                : (writeData.count - offset)
                            let end = min(writeData.count, offset + available)
                            let chunk = writeData.subdata(in: offset..<end)
                            offset = end
                            try await atpClient.sendResponse(
                                destination: destination,
                                transactionID: header.transactionID,
                                userBytes: 0,
                                payload: chunk,
                                endOfMessage: true
                            )
                        }
                    }
                }
            } else {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        throw AFPError.protocolError("ASP Write timeout.")
    }
}

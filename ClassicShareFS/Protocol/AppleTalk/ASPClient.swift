import Foundation
import AppleTalkCore
import Logging

struct ASPCommandResponse {
    let resultCode: UInt32
    let payload: Data
}

struct ASPWriteResponse {
    let resultCode: UInt32
    let payload: Data
}

actor ASPClient {
    private let logger = Logger(label: "com.classicshare.asp")
    private let dispatcher: AppleTalkPacketDispatcher
    private let atpClient: ATPClient
    private let sourceSocket: UInt8
    private let serverSLS: AppleTalkAddress
    private var serverSSS: AppleTalkAddress?
    private var sessionID: UInt8 = 0
    private var sequenceNumber: UInt16 = 0

    init(dispatcher: AppleTalkPacketDispatcher, serverSLS: AppleTalkAddress, sourceSocket: UInt8) {
        self.dispatcher = dispatcher
        self.serverSLS = serverSLS
        self.sourceSocket = sourceSocket
        self.atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: sourceSocket)
    }

    func openSession() async throws {
        logger.debug("openSession: sending to serverSLS \(serverSLS.network).\(serverSLS.node).\(serverSLS.socket)")
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: sourceSocket, version: ASPConstants.version)
        logger.trace("openSession request userBytes: 0x\(String(userBytes, radix: 16)) (func=\(ASPConstants.functionOpen), WSS=\(sourceSocket), ver=0x\(String(ASPConstants.version, radix: 16)))")

        let response = try await atpClient.sendRequest(destination: serverSLS, userBytes: userBytes, payload: Data(), exactlyOnce: true)

        // Classic Mac returns: SSS (byte 0), SessionID (byte 1), Error (bytes 2-3)
        let sss = UInt8((response.userBytes >> 24) & 0xFF)
        let sessID = UInt8((response.userBytes >> 16) & 0xFF)
        let error = UInt16(response.userBytes & 0xFFFF)

        logger.trace("openSession RESPONSE raw userBytes: 0x\(String(format: "%08X", response.userBytes))")
        logger.trace("  Parsed: SSS=\(sss) (0x\(String(format: "%02X", sss))), sessionID=\(sessID) (0x\(String(format: "%02X", sessID))), error=\(error)")

        if error != 0 {
            throw AFPError.protocolError("ASP OpenSess failed: \(error)")
        }

        sessionID = sessID
        serverSSS = AppleTalkAddress(network: serverSLS.network, node: serverSLS.node, socket: sss)
        sequenceNumber = 0

        // Tell dispatcher our session ID so background handlers filter correctly
        await dispatcher.setSessionID(sessID)

        logger.info("session opened: SSS=\(serverSSS!), sessionID=\(sessionID)")

        // Short delay to let server initialize
        // Background handlers automatically respond to AEP/Tickle/CloseSession during this time
        logger.debug("Waiting briefly for server to initialize session...")
        try await Task.sleep(nanoseconds: 500_000_000) // 500ms
        logger.debug("Session ready, sending commands")
    }

    func sendTickle() async throws {
        let userBytes = ASPConstants.tickleUserBytes(sessionID: sessionID)
        logger.trace("sendTickle: sessionID=\(sessionID) to SLS \(serverSLS.socket)")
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
        logger.debug("sendCommand: SSS=\(serverSSS), sessionID=\(sessionID), seq=\(seq)")
        logger.trace("  ATP userBytes=0x\(String(format: "%08X", userBytes)) (func=\(ASPConstants.functionCommand), sess=\(sessionID), seq=\(seq))")
        logger.trace("  AFP payload (\(commandBlock.count) bytes): \(commandBlock.prefix(20).map { String(format: "%02X", $0) }.joined(separator: " "))\(commandBlock.count > 20 ? "..." : "")")

        let response = try await atpClient.sendRequest(destination: serverSSS, userBytes: userBytes, payload: commandBlock, exactlyOnce: true)
        logger.debug("command response: resultCode=0x\(String(format: "%08X", response.userBytes)), payload=\(response.payload.count) bytes")
        return ASPCommandResponse(resultCode: response.userBytes, payload: response.payload)
    }

    func sendWrite(_ commandBlock: Data, writeData: Data) async throws -> ASPWriteResponse {
        guard let serverSSS else {
            throw AFPError.protocolError("ASP session not open")
        }
        let sequence = nextSequence()
        let userBytes = ASPConstants.commandUserBytes(function: ASPConstants.functionWrite, sessionID: sessionID, sequence: sequence)
        let requestPayload = buildWritePayload(commandBlock: commandBlock)

        // Enable WriteContinue capture before sending
        await dispatcher.beginWriteCapture(sequence: sequence)
        defer {
            Task { await dispatcher.endWriteCapture(sequence: sequence) }
        }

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
        // Return current value, then increment for next call
        // Mac OS 9 sends seq=0 for the first command, so we must start at 0
        let current = sequenceNumber
        sequenceNumber &+= 1
        // After wrap, skip 0 since 0 should only be used for the first command
        if sequenceNumber == 0 {
            sequenceNumber = 1
        }
        return current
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
            // Check for WriteContinue requests
            if let request = await dispatcher.pollWriteContinue(sequence: sequence) {
                // Respond with data chunk
                let available = request.bufferSize
                let end = min(writeData.count, offset + available)
                let chunk = writeData.subdata(in: offset..<end)
                offset = end

                logger.trace("Write: Responding to WriteContinue TID=0x\(String(format: "%04X", request.transactionID)) with \(chunk.count) bytes (offset now \(offset))")

                try await atpClient.sendResponse(
                    destination: request.destination,
                    transactionID: request.transactionID,
                    userBytes: 0,
                    payload: chunk,
                    endOfMessage: true
                )
            }

            // Check for final response (non-blocking poll via dispatcher)
            // The response will be matched by our original transactionID
            if let response = await dispatcher.waitForResponse(transactionID: transactionID, timeoutSeconds: 0.05) {
                logger.debug("Write: Got final response resultCode=0x\(String(format: "%08X", response.userBytes))")
                return ASPWriteResponse(resultCode: response.userBytes, payload: response.payload)
            }

            try await Task.sleep(nanoseconds: 50_000_000)
        }

        throw AFPError.protocolError("ASP Write timeout.")
    }
}

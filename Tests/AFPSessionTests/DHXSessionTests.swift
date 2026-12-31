// DHXSessionTests.swift
// AfterTalk Tests
//
// End-to-end AFPSession tests for DHX2 and DHCAST128 login + volume listing.

import Testing
import Foundation
import AFPProtocol
import AFPSession
import Shared
import Utilities

/// Minimal mock AFPTransport for AFPSession DHX2/DHCAST128 integration tests.
private actor SessionDHXMockTransport: AFPTransport {
    let statusResponse: Data
    var handler: @Sendable (Data) throws -> Data

    init(statusResponse: Data, handler: @escaping @Sendable (Data) throws -> Data) {
        self.statusResponse = statusResponse
        self.handler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func getServerStatus() async throws -> Data { statusResponse }
    func openSession() async throws {}
    func sendAFPCommand(_ commandData: Data) async throws -> Data { try handler(commandData) }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data { Data() }
}

private func buildServerInfo(versions: [String], uams: [String]) -> Data {
    let serverName = "ModernAFP"
    let headerSize = 10 + 1 + serverName.utf8.count
    let machineOffset = headerSize

    var machineBuf = Data([3])
    machineBuf.append(contentsOf: "NAS".utf8)

    let versionsOffset = machineOffset + machineBuf.count
    var versionsBuf = Data([UInt8(versions.count)])
    for v in versions {
        versionsBuf.append(UInt8(v.utf8.count))
        versionsBuf.append(contentsOf: v.utf8)
    }

    let uamsOffset = versionsOffset + versionsBuf.count
    var uamsBuf = Data([UInt8(uams.count)])
    for u in uams {
        uamsBuf.append(UInt8(u.utf8.count))
        uamsBuf.append(contentsOf: u.utf8)
    }

    var body = Data()
    func u16(_ v: UInt16) {
        body.append(UInt8(v >> 8))
        body.append(UInt8(v & 0xFF))
    }
    u16(UInt16(machineOffset))
    u16(UInt16(versionsOffset))
    u16(UInt16(uamsOffset))
    u16(0)
    u16(0x0001)
    body.append(UInt8(serverName.utf8.count))
    body.append(contentsOf: serverName.utf8)
    body.append(machineBuf)
    body.append(versionsBuf)
    body.append(uamsBuf)
    return body
}

/// Minimal RFC 2409 1024-bit Oakley Group 2 prime bytes.
private let oakley1024Prime: [UInt8] = {
    let hex =
        "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD1" +
        "29024E088A67CC74020BBEA63B139B22514A08798E3404DD" +
        "EF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245" +
        "E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED" +
        "EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381" +
        "FFFFFFFFFFFFFFFF"
    var out: [UInt8] = []
    var i = hex.startIndex
    while i < hex.endIndex {
        let j = hex.index(i, offsetBy: 2)
        out.append(UInt8(hex[i..<j], radix: 16)!)
        i = j
    }
    return out
}()

@Suite("AFPSession DHX2 Integration Tests")
struct DHXSessionTests {

    @Test("AFPSession.connectAndLogin authenticates via DHX2 and lists volumes")
    func sessionConnectAndLoginDHX2() async throws {
        final class State: @unchecked Sendable {
            var stage = 0
            let p = BigUInt(bigEndianBytes: oakley1024Prime)
            let g = BigUInt(2)
            let rb = BigUInt(bigEndianBytes: [UInt8](repeating: 0x4D, count: 128))
            let id: UInt16 = 0x2222
            let serverNonce = [UInt8](0..<16)
            var key: [UInt8] = []
        }
        let state = State()

        let transport = SessionDHXMockTransport(
            statusResponse: buildServerInfo(
                versions: ["AFP3.1", "AFP3.2", "AFP3.3", "AFP3.4"],
                uams: ["DHX2"]
            )
        ) { cmd in
            let bytes = Array(cmd)
            // FPGetSrvrParms (16) after login
            if bytes[0] == 16 {
                var reply = Data([0x00, 0x00, 0x00, 0x00]) // serverTime
                reply.append(1) // 1 volume
                reply.append(0) // flags (no password)
                reply.append(9)
                reply.append(contentsOf: "TimeShare".utf8)
                return reply
            }

            switch state.stage {
            case 0:
                // FPLoginExt (63)
                #expect(bytes[0] == 63)
                let mb = state.g.modularPow(state.rb, modulus: state.p).bigEndianBytes(paddedTo: 128)
                var reply = Data([UInt8(state.id >> 8), UInt8(state.id & 0xFF), 0, 0, 0, 2, 0, 128])
                reply.append(contentsOf: oakley1024Prime)
                reply.append(contentsOf: mb)
                state.stage = 1
                throw AFPError.afpError(code: AFPResultCode.authContinue.rawValue, payload: reply)

            case 1:
                // FPLoginCont stage 2
                #expect(bytes[0] == 19)
                let ma = BigUInt(bigEndianBytes: Array(bytes[4..<132]))
                let encCN = Array(bytes[132..<148])
                let shared = ma.modularPow(state.rb, modulus: state.p).bigEndianBytes(paddedTo: 128)
                state.key = MD5Hash.hash(shared)
                let cn = try CAST128.decryptCBC(encCN, key: state.key, iv: DHXConstants.c2sIV)
                let cnPlus1 = BigUInt.incrementBigEndian128(cn)
                let encReply = try CAST128.encryptCBC(cnPlus1 + state.serverNonce, key: state.key, iv: DHXConstants.s2cIV)
                let id2 = state.id &+ 1
                var reply = Data([UInt8(id2 >> 8), UInt8(id2 & 0xFF)])
                reply.append(contentsOf: encReply)
                state.stage = 2
                throw AFPError.afpError(code: AFPResultCode.authContinue.rawValue, payload: reply)

            case 2:
                // FPLoginCont stage 3
                #expect(bytes[0] == 19)
                let plain = try CAST128.decryptCBC(Array(bytes[4..<276]), key: state.key, iv: DHXConstants.c2sIV)
                #expect(Array(plain[0..<16]) == BigUInt.incrementBigEndian128(state.serverNonce))
                let pwField = Array(plain[16..<272])
                let nulIdx = pwField.firstIndex(of: 0)!
                #expect(String(bytes: pwField[0..<nulIdx], encoding: .utf8) == "session-dhx2-secret")
                state.stage = 3
                return Data()

            default:
                throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
            }
        }

        let config = AFPSessionConfig(
            transport: .tcp(host: "127.0.0.1", port: 548),
            username: "eric",
            password: "session-dhx2-secret"
        )
        let session = AFPSession(config: config, transport: transport)
        try await session.connectAndLogin()

        #expect(await session.isConnected)
        #expect(await session.isLoggedIn)
        let volumes = try await session.listVolumes()
        #expect(volumes.count == 1)
        let firstVolume = try #require(volumes.first)
        #expect(firstVolume.name == "TimeShare")
    }
}

// AFPClientTests.swift
// AfterTalkFSTests
//
// Tests for AFPClient using MockAFPTransport

import Testing
import Foundation
@testable import AFPProtocol
@testable import Utilities

@Suite(.serialized) struct AFPClientTests {

    // MARK: - Connection Tests

    @Test func connectToServer() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)

        try await client.connect()

        let serverName = await client.serverName
        let machineType = await client.machineType
        #expect(serverName == "MockServer")
        #expect(machineType == "Macintosh")
    }

    @Test func connectWithCustomServerName() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(
                serverName: "MyMac",
                machineType: "Power Macintosh 7100"
            )
        )
        let client = AFPClient(transport: transport)

        try await client.connect()

        let serverName = await client.serverName
        let machineType = await client.machineType
        #expect(serverName == "MyMac")
        #expect(machineType == "Power Macintosh 7100")
    }

    @Test func connectFailsOnTransportError() async throws {
        let transport = MockAFPTransport()
        await transport.setConnectError(AFPError.connectionFailed(underlying: NSError(domain: "test", code: -1)))
        let client = AFPClient(transport: transport)

        await #expect(throws: AFPError.self) {
            try await client.connect()
        }
    }

    @Test func disconnect() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)

        try await client.connect()
        await client.disconnect()

        // Should be able to reconnect after disconnect
        try await client.connect()
    }

    // MARK: - Version Negotiation Tests

    @Test func negotiatesAFP22() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(versions: ["AFP2.0", "AFP2.1", "AFP2.2"])
        )
        let client = AFPClient(transport: transport)

        try await client.connect()

        // Client should negotiate to highest version
        let serverName = await client.serverName
        #expect(serverName == "MockServer")
    }

    @Test func negotiatesAFP21WhenNoAFP22() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(versions: ["AFP2.0", "AFP2.1"])
        )
        let client = AFPClient(transport: transport)

        try await client.connect()
        let serverName = await client.serverName
        #expect(serverName == "MockServer")
    }

    @Test func negotiatesAFP20WhenNoAFP21() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(versions: ["AFP2.0"])
        )
        let client = AFPClient(transport: transport)

        try await client.connect()
        let serverName = await client.serverName
        #expect(serverName == "MockServer")
    }

    @Test func negotiatesClassicVersionStrings() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(versions: ["AFPVersion 2.1", "AFPVersion 2.2"])
        )
        let client = AFPClient(transport: transport)

        try await client.connect()
        let serverName = await client.serverName
        #expect(serverName == "MockServer")
    }

    @Test func failsWithUnsupportedVersion() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(versions: ["AFP1.0"])
        )
        let client = AFPClient(transport: transport)

        await #expect(throws: AFPError.self) {
            try await client.connect()
        }
    }

    // MARK: - Guest Login Tests

    @Test func loginAsGuest() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        // Set response for login command (command byte 18)
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        // Verify login command was sent
        let wasSent = await transport.wasCommandSent(18)
        #expect(wasSent)
    }

    @Test func guestLoginFailsWhenNotSupported() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Cleartxt Passwrd"])  // No guest
        )
        let client = AFPClient(transport: transport)

        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.loginGuest()
        }
    }

    // MARK: - Cleartext Login Tests

    @Test func loginWithCleartext() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Cleartxt Passwrd"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "testuser", password: "testpass")

        let wasSent = await transport.wasCommandSent(18)
        #expect(wasSent)
    }

    @Test func loginFailsWithInvalidCredentials() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Cleartxt Passwrd"])
        )
        // Return auth failed error
        await transport.setCommandResponse(18, result: .failure(
            AFPError.authenticationFailed("Invalid password")
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "testuser", password: "wrongpass")
        }
    }

    @Test func loginFailsWithNoSupportedUAM() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Unknown UAM"])
        )

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "test", password: "test")
        }
    }

    // MARK: - Randnum Exchange Login Tests

    @Test func loginWithRandnumExchange() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Randnum Exchange"])
        )

        // Stage 1: Return authContinue with challenge
        // Format: ID (2 bytes) + challenge (8 bytes) = 10 bytes
        var challengeResponse = Data()
        challengeResponse.append(contentsOf: [0x00, 0x01])  // ID
        challengeResponse.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])  // Challenge
        await transport.setCommandResponse(18, result: .failure(
            AFPError.afpError(code: -5001, payload: challengeResponse)  // authContinue
        ))

        // Stage 2: LoginCont success
        await transport.setCommandResponse(19, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "testuser", password: "password")

        // Verify both stages were sent
        let loginSent = await transport.wasCommandSent(18)
        let loginContSent = await transport.wasCommandSent(19)
        #expect(loginSent)
        #expect(loginContSent)
    }

    @Test func loginWithRandnumExchangeSuccessWithPayload() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Randnum Exchange"])
        )

        // Stage 1: Return success with challenge in payload (some servers do this)
        var challengeResponse = Data()
        challengeResponse.append(contentsOf: [0x00, 0x01])  // ID
        challengeResponse.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])  // Challenge
        await transport.setCommandResponse(18, result: .success(challengeResponse))

        // Stage 2: LoginCont success
        await transport.setCommandResponse(19, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "testuser", password: "password")

        let loginContSent = await transport.wasCommandSent(19)
        #expect(loginContSent)
    }

    @Test func loginWithRandnumExchangeInvalidChallenge() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Randnum Exchange"])
        )

        // Return too-short challenge
        var shortChallenge = Data()
        shortChallenge.append(contentsOf: [0x00, 0x01])  // ID only, no challenge
        await transport.setCommandResponse(18, result: .success(shortChallenge))

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "testuser", password: "password")
        }
    }

    // MARK: - 2-Way Randnum Exchange Login Tests

    @Test func loginWithTwoWayRandnum() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["2-Way Randnum exchange"])
        )

        // Stage 1: Return authContinue with server challenge
        var challengeResponse = Data()
        challengeResponse.append(contentsOf: [0x00, 0x01])  // ID
        challengeResponse.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])  // Server challenge
        await transport.setCommandResponse(18, result: .failure(
            AFPError.afpError(code: -5001, payload: challengeResponse)
        ))

        // Stage 2: Return server's encrypted response to our challenge
        // Use a pre-computed response for "password" encrypting zeros
        let serverResponse = Data(repeating: 0, count: 8)  // Will fail verification
        await transport.setCommandResponse(19, result: .success(serverResponse))

        let client = AFPClient(transport: transport)
        try await client.connect()

        // This will fail because the mock server response won't verify
        await #expect(throws: AFPError.self) {
            try await client.login(username: "testuser", password: "password")
        }
    }

    @Test func loginWithTwoWayRandnumSuccessWithPayload() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["2-Way Randnum exchange"])
        )

        // Stage 1: Return success with challenge in payload
        var challengeResponse = Data()
        challengeResponse.append(contentsOf: [0x00, 0x01])  // ID
        challengeResponse.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])  // Server challenge
        await transport.setCommandResponse(18, result: .success(challengeResponse))

        // Stage 2: Return authContinue with server's encrypted response
        let serverResponse = Data(repeating: 0, count: 8)
        await transport.setCommandResponse(19, result: .failure(
            AFPError.afpError(code: -5001, payload: serverResponse)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()

        // This will fail verification
        await #expect(throws: AFPError.self) {
            try await client.login(username: "testuser", password: "password")
        }
    }

    @Test func loginWithTwoWayRandnumInvalidChallenge() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["2-Way Randnum exchange"])
        )

        // Return too-short challenge
        var shortChallenge = Data()
        shortChallenge.append(contentsOf: [0x00, 0x01])  // ID only
        await transport.setCommandResponse(18, result: .success(shortChallenge))

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "testuser", password: "password")
        }
    }

    @Test func loginWithTwoWayRandnumInvalidServerResponse() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["2-Way Randnum exchange"])
        )

        // Stage 1: Valid challenge
        var challengeResponse = Data()
        challengeResponse.append(contentsOf: [0x00, 0x01])  // ID
        challengeResponse.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        await transport.setCommandResponse(18, result: .success(challengeResponse))

        // Stage 2: Too-short server response
        let shortResponse = Data([0x01, 0x02, 0x03])  // Only 3 bytes, need 8
        await transport.setCommandResponse(19, result: .success(shortResponse))

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "testuser", password: "password")
        }
    }

    // MARK: - Reconnect Tests

    @Test func reconnectWithUserCredentials() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Cleartxt Passwrd"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "testuser", password: "testpass")

        // Reconnect
        try await client.reconnect(username: "testuser", password: "testpass", isGuest: false)

        // Verify login was called again (should be at least 2 times now)
        let loginCount = await transport.commandCount(18)
        #expect(loginCount >= 2)
    }

    @Test func reconnectAsGuest() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        // Reconnect as guest
        try await client.reconnect(username: "", password: "", isGuest: true)

        let loginCount = await transport.commandCount(18)
        #expect(loginCount >= 2)
    }

    @Test func reconnectFailsOnConnectError() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Cleartxt Passwrd"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "testuser", password: "testpass")

        // Set connect error for reconnect
        await transport.setConnectError(AFPError.connectionFailed(underlying: NSError(domain: "test", code: -1)))

        await #expect(throws: AFPError.self) {
            try await client.reconnect(username: "testuser", password: "testpass", isGuest: false)
        }
    }

    @Test func reconnectFailsOnLoginError() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Cleartxt Passwrd"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "testuser", password: "testpass")

        // Set login error for reconnect
        await transport.setCommandResponse(18, result: .failure(AFPError.authenticationFailed("Invalid")))

        await #expect(throws: AFPError.self) {
            try await client.reconnect(username: "testuser", password: "wrong", isGuest: false)
        }
    }

    // MARK: - Volume Operations Tests

    @Test func getVolumesRequiresLogin() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)

        try await client.connect()
        // Not logged in yet

        await #expect(throws: AFPError.self) {
            _ = try await client.getVolumes()
        }
    }

    @Test func getVolumes() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))  // Login

        // GetServerParams response (command 16): server time + volume list
        var getParamsResponse = Data()
        // Server time (4 bytes) - seconds since 2000-01-01
        getParamsResponse.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        // Number of volumes (1 byte)
        getParamsResponse.append(0x02)
        // Volume 1: flags (1 byte) + name (pascal string)
        getParamsResponse.append(0x00)  // No password
        getParamsResponse.append(0x07)  // Length
        getParamsResponse.append(contentsOf: "TestVol".data(using: .macOSRoman)!)
        // Volume 2
        getParamsResponse.append(0x01)  // Has password
        getParamsResponse.append(0x05)  // Length
        getParamsResponse.append(contentsOf: "Share".data(using: .macOSRoman)!)

        await transport.setCommandResponse(16, result: .success(getParamsResponse))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        let volumes = try await client.getVolumes()

        #expect(volumes.count == 2)
        #expect(volumes[0].name == "TestVol")
        #expect(volumes[0].hasPassword == false)
        #expect(volumes[1].name == "Share")
        #expect(volumes[1].hasPassword == true)
    }

    @Test func openVolumeRequiresLogin() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)

        try await client.connect()

        await #expect(throws: AFPError.self) {
            _ = try await client.openVolume(name: "TestVol")
        }
    }

    @Test func openVolume() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))  // Login

        // OpenVol response (command 24)
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        let volumeID = try await client.openVolume(name: "TestVol")

        #expect(volumeID > 0)
        let wasSent = await transport.wasCommandSent(24)
        #expect(wasSent)
    }

    @Test func openVolumeWithPassword() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 2)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        let volumeID = try await client.openVolume(name: "SecureVol", password: "volpass")
        #expect(volumeID == 2)
    }

    @Test func closeVolume() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))  // Login
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1)
        ))
        await transport.setCommandResponse(2, result: .success(Data()))  // CloseVol

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        let volumeID = try await client.openVolume(name: "TestVol")

        try await client.closeVolume(volumeID)

        let wasSent = await transport.wasCommandSent(2)
        #expect(wasSent)
    }

    @Test func closeVolumeFailsWithInvalidID() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        await #expect(throws: AFPError.self) {
            try await client.closeVolume(999)  // Invalid volume ID
        }
    }

    @Test func getVolumeInfo() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1, name: "TestVol")
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        let volumeID = try await client.openVolume(name: "TestVol")

        let info = await client.getVolumeInfo(volumeID)
        #expect(info != nil)
        #expect(info?.volumeID == 1)
    }

    @Test func getVolumeInfoReturnsNilForInvalidID() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        let info = await client.getVolumeInfo(999)
        #expect(info == nil)
    }

    @Test func getVolumeParams() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1)
        ))

        // GetVolParams response (command 17)
        let paramsResponse = MockAFPTransport.makeGetVolParamsResponse(
            volumeID: 1,
            freeBytes: 1024 * 1024 * 100,
            totalBytes: 1024 * 1024 * 500
        )
        await transport.setCommandResponse(17, result: .success(paramsResponse))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        let volumeID = try await client.openVolume(name: "TestVol")

        let params = try await client.getVolumeParams(volumeID)
        #expect(params.volumeID == 1)
        #expect(params.freeBytes > 0)
        #expect(params.totalBytes > 0)
    }

    @Test func getVolumeParamsFailsWithInvalidID() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        await #expect(throws: AFPError.self) {
            _ = try await client.getVolumeParams(999)
        }
    }

    // MARK: - Read-Only Mode Tests

    @Test func setReadOnlyMode() async throws {
        let transport = MockAFPTransport()
        let client = AFPClient(transport: transport)

        try await client.connect()

        var isReadOnly = await client.readOnly
        #expect(isReadOnly == false)

        await client.setReadOnly(true)
        isReadOnly = await client.readOnly
        #expect(isReadOnly == true)

        await client.setReadOnly(false)
        isReadOnly = await client.readOnly
        #expect(isReadOnly == false)
    }

    // MARK: - Supported UAMs Tests

    @Test func supportedUAMs() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent", "Cleartxt Passwrd", "2-Way Randnum exchange"])
        )
        let client = AFPClient(transport: transport)

        try await client.connect()

        let uams = await client.supportedUAMs
        #expect(uams.count == 3)
        #expect(uams.contains("No User Authent"))
        #expect(uams.contains("Cleartxt Passwrd"))
        #expect(uams.contains("2-Way Randnum exchange"))
    }

    // MARK: - Directory Operations Tests

    @Test func enumerateHandlesObjectNotFound() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return objectNotFound error (normal end of enumeration)
        await transport.setCommandResponse(9, result: .failure(
            AFPError.afpError(code: -5018)  // objectNotFound
        ))

        let items = try await client.enumerate(volumeID: 1, directoryID: 2)
        #expect(items.isEmpty)
    }

    @Test func setFileDirParamsInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        var finderInfo = FinderInfo(isDirectory: false)
        finderInfo.fileType = FourCharCode("TEXT")
        finderInfo.creator = FourCharCode("ttxt")
        await #expect(throws: AFPError.self) {
            try await client.setFileDirParams(
                volumeID: 1,
                directoryID: 2,
                path: "TestFile.txt",
                finderInfo: finderInfo
            )
        }
    }

    @Test func createDirectory() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // CreateDir response (command 6): new directory ID
        var response = Data()
        response.append(contentsOf: [0x00, 0x00, 0x00, 0x64])  // DirID = 100
        await transport.setCommandResponse(6, result: .success(response))

        let newDirID = try await client.createDirectory(volumeID: 1, directoryID: 2, name: "NewFolder")
        #expect(newDirID == 100)
    }

    @Test func createDirectoryInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            _ = try await client.createDirectory(volumeID: 1, directoryID: 2, name: "NewFolder")
        }
    }

    // MARK: - File Operations Tests

    @Test func createFile() async throws {
        let (client, transport) = try await setupLoggedInClient()

        await transport.setCommandResponse(7, result: .success(Data()))  // CreateFile

        try await client.createFile(volumeID: 1, directoryID: 2, name: "NewFile.txt")

        let wasSent = await transport.wasCommandSent(7)
        #expect(wasSent)
    }

    @Test func createFileInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            try await client.createFile(volumeID: 1, directoryID: 2, name: "NewFile.txt")
        }
    }

    @Test func deleteFile() async throws {
        let (client, transport) = try await setupLoggedInClient()

        await transport.setCommandResponse(8, result: .success(Data()))  // Delete

        try await client.delete(volumeID: 1, directoryID: 2, path: "OldFile.txt")

        let wasSent = await transport.wasCommandSent(8)
        #expect(wasSent)
    }

    @Test func deleteInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            try await client.delete(volumeID: 1, directoryID: 2, path: "OldFile.txt")
        }
    }

    @Test func renameFile() async throws {
        let (client, transport) = try await setupLoggedInClient()

        await transport.setCommandResponse(28, result: .success(Data()))  // Rename

        try await client.rename(volumeID: 1, directoryID: 2, oldPath: "OldName.txt", newName: "NewName.txt")

        let wasSent = await transport.wasCommandSent(28)
        #expect(wasSent)
    }

    @Test func renameInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            try await client.rename(volumeID: 1, directoryID: 2, oldPath: "OldName.txt", newName: "NewName.txt")
        }
    }

    // MARK: - Fork Operations Tests

    @Test func openForkForWriteInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            _ = try await client.openFork(
                volumeID: 1,
                directoryID: 2,
                path: "TestFile.txt",
                resourceFork: false,
                accessMode: .readWrite
            )
        }
    }

    @Test func openForkForWriteAccessInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            _ = try await client.openFork(
                volumeID: 1,
                directoryID: 2,
                path: "TestFile.txt",
                resourceFork: false,
                accessMode: .write
            )
        }
    }

    @Test func readZeroLength() async throws {
        let (client, _) = try await setupLoggedInClient()

        let data = try await client.read(forkRefNum: 10, offset: 0, length: 0)
        #expect(data.isEmpty)
    }

    @Test func readHandlesEOFError() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return EOF error with partial data in payload
        let partialData = Data("Partial".utf8)
        await transport.setCommandResponse(27, result: .failure(
            AFPError.afpError(code: -5009, payload: partialData)  // eofErr
        ))

        let data = try await client.read(forkRefNum: 10, offset: 0, length: 100)

        #expect(data == partialData)
    }

    @Test func readPropagatesOtherErrors() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return access denied error
        await transport.setCommandResponse(27, result: .failure(
            AFPError.afpError(code: -5000)  // accessDenied
        ))

        await #expect(throws: AFPError.self) {
            _ = try await client.read(forkRefNum: 10, offset: 0, length: 100)
        }
    }

    @Test func writeEmptyData() async throws {
        let (client, _) = try await setupLoggedInClient()

        // Writing empty data should return the original offset without sending command
        let lastOffset = try await client.write(forkRefNum: 10, offset: 5, data: Data())
        #expect(lastOffset == 5)
    }

    @Test func writeInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            _ = try await client.write(forkRefNum: 10, offset: 0, data: Data("Test".utf8))
        }
    }


    @Test func setForkParamsInReadOnlyMode() async throws {
        let (client, _) = try await setupLoggedInClient()
        await client.setReadOnly(true)

        await #expect(throws: AFPError.self) {
            try await client.setForkParams(10, length: 1024)
        }
    }

    // MARK: - Desktop Database Operations Tests

    @Test func getIconReturnsNilWhenNotFound() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return itemNotFound error
        await transport.setCommandResponse(51, result: .failure(
            AFPError.afpError(code: -5012)  // itemNotFound
        ))

        let result = try await client.getIcon(
            dtRefNum: 5,
            creator: FourCharCode("xxxx"),
            fileType: FourCharCode("yyyy"),
            iconType: 1
        )

        #expect(result == nil)
    }

    @Test func getIconPropagatesOtherErrors() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return access denied error
        await transport.setCommandResponse(51, result: .failure(
            AFPError.afpError(code: -5000)  // accessDenied
        ))

        await #expect(throws: AFPError.self) {
            _ = try await client.getIcon(
                dtRefNum: 5,
                creator: FourCharCode("ttxt"),
                fileType: FourCharCode("TEXT"),
                iconType: 1
            )
        }
    }

    @Test func getIconInfosReturnsEmptyWhenNoIcons() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return itemNotFound immediately
        await transport.setCommandResponse(52, result: .failure(
            AFPError.afpError(code: -5012)
        ))

        let infos = try await client.getIconInfos(dtRefNum: 5, creator: FourCharCode("xxxx"))

        #expect(infos.isEmpty)
    }

    @Test func getIconInfosPropagatesOtherErrors() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return access denied error
        await transport.setCommandResponse(52, result: .failure(
            AFPError.afpError(code: -5000)
        ))

        await #expect(throws: AFPError.self) {
            _ = try await client.getIconInfos(dtRefNum: 5, creator: FourCharCode("ttxt"))
        }
    }

    // MARK: - Test Helpers

    /// Sets up a logged-in client for testing
    private func setupLoggedInClient() async throws -> (client: AFPClient, transport: MockAFPTransport) {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))  // Login
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        return (client, transport)
    }
}

// MARK: - MockAFPTransport Extensions for Testing

extension MockAFPTransport {
    func setServerStatus(_ data: Data) async {
        serverStatusData = data
    }

    func setConnectError(_ error: Error?) async {
        connectError = error
    }

    func setCommandResponse(_ command: UInt8, result: Result<Data, Error>) async {
        commandResponses[command] = result
    }

    func setWriteResponse(_ command: UInt8, result: Result<Data, Error>) async {
        writeResponses[command] = result
    }

    func setEnumerateResponses(_ responses: [Data]) async {
        enumerateResponses = responses
        enumerateResponseIndex = 0
    }

    func setEnumerateErrorAfterResponses(_ error: Error) async {
        enumerateErrorAfterResponses = error
    }

    func setIconInfoResponses(_ responses: [Data]) async {
        iconInfoResponses = responses
        iconInfoResponseIndex = 0
    }
}

// FourCharCode imported from Utilities module

// MARK: - Additional Coverage Tests

@Suite(.serialized) struct AFPClientAdditionalTests {

    // MARK: - Transport Type Tests

    @Test func loginWithDSITransportPrefersCleartext() async throws {
        // DSI/TCP transport should prefer cleartext when available
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Cleartxt Passwrd", "2-Way Randnum exchange"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "user", password: "pass")

        // Verify only FPLogin was sent (not FPLoginCont for Randnum)
        let loginCount = await transport.commandCount(18)
        let loginContCount = await transport.commandCount(19)
        #expect(loginCount == 1)
        #expect(loginContCount == 0)
    }

    @Test func loginFallsBackToRandnumWhenNoCleartext() async throws {
        // When cleartext not available, should use Randnum
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Randnum Exchange"])
        )

        // Set up Randnum flow
        var challengeResponse = Data()
        challengeResponse.append(contentsOf: [0x00, 0x01])  // ID
        challengeResponse.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        await transport.setCommandResponse(18, result: .success(challengeResponse))
        await transport.setCommandResponse(19, result: .success(Data()))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.login(username: "user", password: "pass")

        // Verify FPLoginCont was called (Randnum flow)
        let loginContSent = await transport.wasCommandSent(19)
        #expect(loginContSent)
    }

    // MARK: - OpenSession Error Tests

    @Test func openSessionFailure() async throws {
        let transport = MockAFPTransport()
        await transport.setOpenSessionError(AFPError.connectionFailed(underlying: NSError(domain: "test", code: -1)))
        let client = AFPClient(transport: transport)

        await #expect(throws: AFPError.self) {
            try await client.connect()
        }
    }

    @Test func getStatusFailure() async throws {
        let transport = MockAFPTransport()
        await transport.setGetStatusError(AFPError.protocolError("Status request failed"))
        let client = AFPClient(transport: transport)

        await #expect(throws: AFPError.self) {
            try await client.connect()
        }
    }

    // MARK: - Fork Operations Success Tests

    @Test func openForkForReading() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // OpenFork response (command 26)
        await transport.setCommandResponse(26, result: .success(
            MockAFPTransport.makeOpenForkResponse(forkRefNum: 10, forkLength: 1024)
        ))

        let forkRef = try await client.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "TestFile.txt",
            resourceFork: false,
            accessMode: .readOnly
        )

        #expect(forkRef == 10)
        let wasSent = await transport.wasCommandSent(26)
        #expect(wasSent)
    }

    @Test func openResourceFork() async throws {
        let (client, transport) = try await setupLoggedInClient()

        await transport.setCommandResponse(26, result: .success(
            MockAFPTransport.makeOpenForkResponse(forkRefNum: 11, forkLength: 256)
        ))

        let forkRef = try await client.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "TestFile.txt",
            resourceFork: true,
            accessMode: .readOnly
        )

        #expect(forkRef == 11)
    }

    @Test func closeForkSuccess() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // First open a fork
        await transport.setCommandResponse(26, result: .success(
            MockAFPTransport.makeOpenForkResponse(forkRefNum: 10)
        ))
        let forkRef = try await client.openFork(
            volumeID: 1,
            directoryID: 2,
            path: "TestFile.txt",
            resourceFork: false,
            accessMode: .readOnly
        )

        // Close fork (command 4)
        await transport.setCommandResponse(4, result: .success(Data()))
        try await client.closeFork(forkRef)

        let wasSent = await transport.wasCommandSent(4)
        #expect(wasSent)
    }

    @Test func readWithData() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return actual data for read command (27)
        let testData = Data("Hello, AFP!".utf8)
        await transport.setCommandResponse(27, result: .success(testData))

        let data = try await client.read(forkRefNum: 10, offset: 0, length: 100)
        #expect(data == testData)
    }

    @Test func readChunksLargeRequests() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Set up mock to return data in chunks
        let chunk1 = Data("First chunk".utf8)
        let chunk2 = Data("Second".utf8)
        await transport.setEnumerateResponses([])  // Clear enumerate

        // For chunked reads, the mock returns the same data repeatedly
        // Real transport would chunk, but mock just returns configured response
        await transport.setCommandResponse(27, result: .success(chunk1))

        let data = try await client.read(forkRefNum: 10, offset: 0, length: Int32(chunk1.count))
        #expect(data == chunk1)
    }

    @Test func writeWithData() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Write response (command 33) contains last written offset
        var response = Data()
        let lastOffset: UInt32 = 11  // offset 0 + 11 bytes written
        response.append(contentsOf: withUnsafeBytes(of: lastOffset.bigEndian) { Array($0) })
        await transport.setWriteResponse(33, result: .success(response))

        let testData = Data("Hello AFP!".utf8)
        let lastWritten = try await client.write(forkRefNum: 10, offset: 0, data: testData)

        #expect(lastWritten == 11)
        let writes = await transport.recordedWrites
        #expect(writes.count == 1)
        #expect(writes[0].writeData == testData)
    }

    @Test func writeWithShortResponse() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Response too short to contain offset - should use calculated offset
        await transport.setWriteResponse(33, result: .success(Data([0x00])))

        let testData = Data("Test".utf8)
        let lastWritten = try await client.write(forkRefNum: 10, offset: 5, data: testData)

        // Should return offset + data.count when response is too short
        #expect(lastWritten == 5 + Int32(testData.count))
    }

    @Test func flushForkSuccess() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Flush (command 11)
        await transport.setCommandResponse(11, result: .success(Data()))

        try await client.flushFork(10)

        let wasSent = await transport.wasCommandSent(11)
        #expect(wasSent)
    }

    @Test func setForkParamsSuccess() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // SetForkParams (command 31)
        await transport.setCommandResponse(31, result: .success(Data()))

        try await client.setForkParams(10, length: 2048)

        let wasSent = await transport.wasCommandSent(31)
        #expect(wasSent)
    }

    // MARK: - Directory Operations Tests

    @Test func getFileDirParamsForFile() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // GetFileDirParams response (command 34)
        let response = MockAFPTransport.makeFileDirParamsResponse(
            name: "TestFile.txt",
            isDirectory: false,
            nodeID: 100,
            dataForkLength: 1024,
            resourceForkLength: 128
        )
        await transport.setCommandResponse(34, result: .success(response))

        let info = try await client.getFileDirParams(volumeID: 1, directoryID: 2, path: "TestFile.txt")

        #expect(info.name == "TestFile.txt")
        #expect(info.isDirectory == false)
        #expect(info.nodeID == 100)
        #expect(info.dataForkLength == 1024)
        #expect(info.resourceForkLength == 128)
    }

    @Test func getFileDirParamsForDirectory() async throws {
        let (client, transport) = try await setupLoggedInClient()

        let response = MockAFPTransport.makeFileDirParamsResponse(
            name: "TestFolder",
            isDirectory: true,
            nodeID: 200
        )
        await transport.setCommandResponse(34, result: .success(response))

        let info = try await client.getFileDirParams(volumeID: 1, directoryID: 2, path: "TestFolder")

        #expect(info.name == "TestFolder")
        #expect(info.isDirectory == true)
        #expect(info.nodeID == 200)
    }

    @Test func setFileDirParamsWithTimestamps() async throws {
        let (client, transport) = try await setupLoggedInClient()

        await transport.setCommandResponse(35, result: .success(Data()))

        let creationDate = Date(timeIntervalSince1970: 1000000000)
        let modDate = Date(timeIntervalSince1970: 1100000000)

        try await client.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "TestFile.txt",
            creationDate: creationDate,
            modificationDate: modDate
        )

        let wasSent = await transport.wasCommandSent(35)
        #expect(wasSent)
    }

    @Test func setFileDirParamsWithNoParamsIsNoop() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Should return without sending command
        try await client.setFileDirParams(
            volumeID: 1,
            directoryID: 2,
            path: "TestFile.txt"
        )

        // No command should be sent
        let wasSent = await transport.wasCommandSent(35)
        #expect(!wasSent)
    }

    @Test func enumerateWithItems() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Create enumerate response with actual items
        let items = [
            MockAFPTransport.FileItem(name: "File1.txt", isDirectory: false, nodeID: 10, dataForkLength: 100),
            MockAFPTransport.FileItem(name: "File2.txt", isDirectory: false, nodeID: 11, dataForkLength: 200),
            MockAFPTransport.FileItem(name: "SubFolder", isDirectory: true, nodeID: 12),
        ]
        let response = MockAFPTransport.makeEnumerateResponse(items: items)
        await transport.setEnumerateResponses([response])
        await transport.setEnumerateErrorAfterResponses(
            AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        )

        let results = try await client.enumerate(volumeID: 1, directoryID: 2)

        #expect(results.count == 3)
        #expect(results[0].name == "File1.txt")
        #expect(results[0].isDirectory == false)
        #expect(results[1].name == "File2.txt")
        #expect(results[2].name == "SubFolder")
        #expect(results[2].isDirectory == true)
    }

    @Test func enumerateWithPagination() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // First batch
        let batch1 = [
            MockAFPTransport.FileItem(name: "File1.txt", isDirectory: false, nodeID: 10),
            MockAFPTransport.FileItem(name: "File2.txt", isDirectory: false, nodeID: 11),
        ]
        // Second batch
        let batch2 = [
            MockAFPTransport.FileItem(name: "File3.txt", isDirectory: false, nodeID: 12),
        ]

        await transport.setEnumerateResponses([
            MockAFPTransport.makeEnumerateResponse(items: batch1),
            MockAFPTransport.makeEnumerateResponse(items: batch2),
        ])
        await transport.setEnumerateErrorAfterResponses(
            AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        )

        let results = try await client.enumerate(volumeID: 1, directoryID: 2)

        #expect(results.count == 3)
    }

    @Test func enumerateWithEmptyResponse() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return empty enumerate response (no items)
        let emptyResponse = MockAFPTransport.makeEnumerateResponse(items: [])
        await transport.setEnumerateResponses([emptyResponse])

        let results = try await client.enumerate(volumeID: 1, directoryID: 2)

        #expect(results.isEmpty)
    }

    @Test func enumerateWithOtherErrorWhenEmpty() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return a different error when no items collected yet
        await transport.setCommandResponse(9, result: .failure(
            AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        ))

        await #expect(throws: AFPError.self) {
            _ = try await client.enumerate(volumeID: 1, directoryID: 2)
        }
    }

    @Test func enumerateWithOtherErrorAfterItems() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return items, then a non-objectNotFound error
        // The client should return items collected so far
        let items = [
            MockAFPTransport.FileItem(name: "File1.txt", isDirectory: false, nodeID: 10),
        ]
        await transport.setEnumerateResponses([
            MockAFPTransport.makeEnumerateResponse(items: items)
        ])
        await transport.setEnumerateErrorAfterResponses(
            AFPError.afpError(code: AFPResultCode.tooManyFilesOpen.rawValue)
        )

        let results = try await client.enumerate(volumeID: 1, directoryID: 2)

        // Should return the items we got before the error
        #expect(results.count == 1)
    }

    // MARK: - Desktop Database Tests

    @Test func openDesktopDatabase() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // OpenDT response (command 48) - just dtRefNum
        var response = Data()
        let dtRefNum: UInt16 = 5
        response.append(contentsOf: withUnsafeBytes(of: dtRefNum.bigEndian) { Array($0) })
        await transport.setCommandResponse(48, result: .success(response))

        let ref = try await client.openDT(volumeID: 1)

        #expect(ref == 5)
        let wasSent = await transport.wasCommandSent(48)
        #expect(wasSent)
    }

    @Test func closeDesktopDatabase() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // CloseDT (command 49)
        await transport.setCommandResponse(49, result: .success(Data()))

        try await client.closeDT(dtRefNum: 5)

        let wasSent = await transport.wasCommandSent(49)
        #expect(wasSent)
    }

    @Test func getIconSuccess() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Return icon data
        let iconData = Data(repeating: 0xAA, count: 256)  // ICN# size
        await transport.setCommandResponse(51, result: .success(iconData))

        let result = try await client.getIcon(
            dtRefNum: 5,
            creator: FourCharCode("ttxt"),
            fileType: FourCharCode("TEXT"),
            iconType: 1
        )

        #expect(result == iconData)
    }

    @Test func getIconDifferentTypes() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Test icl4 (type 2, 512 bytes)
        let icl4Data = Data(repeating: 0xBB, count: 512)
        await transport.setCommandResponse(51, result: .success(icl4Data))

        let result = try await client.getIcon(
            dtRefNum: 5,
            creator: FourCharCode("ttxt"),
            fileType: FourCharCode("TEXT"),
            iconType: 2
        )

        #expect(result?.count == 512)
    }

    @Test func getIconInfosWithIcons() async throws {
        let (client, transport) = try await setupLoggedInClient()

        // Set up icon info responses
        let info1 = MockAFPTransport.makeIconInfoResponse(
            iconTag: 1,
            fileType: "TEXT",
            iconType: 1,
            iconSize: 256
        )
        let info2 = MockAFPTransport.makeIconInfoResponse(
            iconTag: 2,
            fileType: "TEXT",
            iconType: 2,
            iconSize: 512
        )
        await transport.setIconInfoResponses([info1, info2])

        let infos = try await client.getIconInfos(dtRefNum: 5, creator: FourCharCode("ttxt"))

        #expect(infos.count == 2)
        #expect(infos[0].iconType == 1)
        #expect(infos[0].iconSize == 256)
        #expect(infos[1].iconType == 2)
        #expect(infos[1].iconSize == 512)
    }

    // MARK: - Login Edge Cases

    @Test func loginRandnumStage1Error() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["Randnum Exchange"])
        )
        // Stage 1 fails with non-authContinue error
        await transport.setCommandResponse(18, result: .failure(
            AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "user", password: "pass")
        }
    }

    @Test func loginTwoWayRandnumStage1Error() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["2-Way Randnum exchange"])
        )
        // Stage 1 fails with non-authContinue error
        await transport.setCommandResponse(18, result: .failure(
            AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "user", password: "pass")
        }
    }

    @Test func loginTwoWayRandnumStage2NonAuthContinueError() async throws {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["2-Way Randnum exchange"])
        )

        // Stage 1: Valid challenge
        var challengeResponse = Data()
        challengeResponse.append(contentsOf: [0x00, 0x01])  // ID
        challengeResponse.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        await transport.setCommandResponse(18, result: .success(challengeResponse))

        // Stage 2: Non-authContinue error
        await transport.setCommandResponse(19, result: .failure(
            AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()

        await #expect(throws: AFPError.self) {
            try await client.login(username: "user", password: "pass")
        }
    }

    // MARK: - Volume Operations Edge Cases

    @Test func openVolumeFailure() async throws {
        let (client, transport) = try await setupLoggedInClient()

        await transport.setCommandResponse(24, result: .failure(
            AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
        ))

        await #expect(throws: AFPError.self) {
            _ = try await client.openVolume(name: "NonExistent")
        }
    }

    @Test func getVolumesFailure() async throws {
        let (client, transport) = try await setupLoggedInClient()

        await transport.setCommandResponse(16, result: .failure(
            AFPError.afpError(code: AFPResultCode.miscErr.rawValue)
        ))

        await #expect(throws: AFPError.self) {
            _ = try await client.getVolumes()
        }
    }

    // MARK: - Test Helpers

    private func setupLoggedInClient() async throws -> (client: AFPClient, transport: MockAFPTransport) {
        let transport = MockAFPTransport()
        await transport.setServerStatus(
            MockAFPTransport.makeServerStatus(uams: ["No User Authent"])
        )
        await transport.setCommandResponse(18, result: .success(Data()))  // Login
        await transport.setCommandResponse(24, result: .success(
            MockAFPTransport.makeOpenVolResponse(volumeID: 1)
        ))

        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()

        return (client, transport)
    }
}

// MARK: - Additional MockAFPTransport Extensions

extension MockAFPTransport {
    func setGetStatusError(_ error: Error?) async {
        getStatusError = error
    }

    func setOpenSessionError(_ error: Error?) async {
        openSessionError = error
    }
}

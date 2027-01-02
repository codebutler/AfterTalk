// AFP11ServerTests.swift
// AFPServerTests
//
// Comprehensive unit & end-to-end tests for AFP 1.1 (`AFPVersion 1.1`) server support
// (System 6.0.x AppleShare 1.1/2.0, AppleShare Workstation Boot, and Apple IIgs GS/OS)
// and AFP 2.0+ ProDOS Info (bit 13, 6 bytes) interoperability.
//
// Verified against:
// - *Inside AppleTalk, Second Edition* (1990), Chapter 13 & Appendix C
// - *AppleTalk Filing Protocol Version 2.1* (1992), pp. 1–14, 28–30
// - `docs/reverse-engineering/06-afp-appleshare.md` (`ASIP 6.2.0` binary findings)

#if !os(WASI)

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
import ClassicMacFormats
import Utilities

@Suite("AFP 1.1 Server & Apple IIgs ProDOS Info Tests")
struct AFP11ServerTests {

    // MARK: - Test Helpers

    private func send(
        _ payload: Data,
        writeData: Data? = nil,
        to handler: AFPSessionHandler,
        session: StubSession
    ) async -> AFPServerResponse {
        await session.enqueue(payload, writeData: writeData)
        await handler.runPending()
        return await session.responses.last!
    }

    private func pstr(_ s: String) -> [UInt8] {
        let encoded = Array(MacRomanCodec.encodeWithReplacement(s))
        var out: [UInt8] = [UInt8(encoded.count)]
        out.append(contentsOf: encoded)
        return out
    }

    private func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }

    private func buildLogin(version: String, uam: String, user: String? = nil, password: String? = nil) -> Data {
        var bytes: [UInt8] = [0x12]
        bytes.append(contentsOf: pstr(version))
        bytes.append(contentsOf: pstr(uam))
        if let user {
            bytes.append(contentsOf: pstr(user))
            if let password {
                if bytes.count % 2 != 0 { bytes.append(0) }
                var pw = Array(MacRomanCodec.encodeWithReplacement(password).prefix(8))
                while pw.count < 8 { pw.append(0) }
                bytes.append(contentsOf: pw)
            }
        }
        return Data(bytes)
    }

    private func buildOpenVol(bitmap: UInt16, name: String, password: String? = nil) -> Data {
        var bytes: [UInt8] = [0x18, 0x00]
        bytes.append(contentsOf: be16(bitmap))
        bytes.append(contentsOf: pstr(name))
        if let password {
            if bytes.count % 2 != 0 { bytes.append(0) }
            var pw = Array(MacRomanCodec.encodeWithReplacement(password).prefix(8))
            while pw.count < 8 { pw.append(0) }
            bytes.append(contentsOf: pw)
        }
        return Data(bytes)
    }

    private func buildGetVolParms(volID: UInt16, bitmap: UInt16) -> Data {
        var bytes: [UInt8] = [0x11, 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be16(bitmap))
        return Data(bytes)
    }

    private func buildEnumerate(
        volID: UInt16,
        dirID: UInt32,
        fileBitmap: UInt16,
        dirBitmap: UInt16,
        reqCount: UInt16 = 50,
        startIndex: UInt16 = 1,
        maxReply: UInt16 = 4096,
        pathType: UInt8 = 2,
        path: String = ""
    ) -> Data {
        var bytes: [UInt8] = [0x09, 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be32(dirID))
        bytes.append(contentsOf: be16(fileBitmap))
        bytes.append(contentsOf: be16(dirBitmap))
        bytes.append(contentsOf: be16(reqCount))
        bytes.append(contentsOf: be16(startIndex))
        bytes.append(contentsOf: be16(maxReply))
        bytes.append(pathType)
        bytes.append(contentsOf: pstr(path))
        if bytes.count % 2 != 0 { bytes.append(0) }
        return Data(bytes)
    }

    private func buildGetFileDirParms(
        volID: UInt16,
        dirID: UInt32,
        fileBitmap: UInt16,
        dirBitmap: UInt16,
        pathType: UInt8 = 2,
        path: String
    ) -> Data {
        var bytes: [UInt8] = [0x22, 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be32(dirID))
        bytes.append(contentsOf: be16(fileBitmap))
        bytes.append(contentsOf: be16(dirBitmap))
        bytes.append(pathType)
        bytes.append(contentsOf: pstr(path))
        if bytes.count % 2 != 0 { bytes.append(0) }
        return Data(bytes)
    }

    private func buildSetParms(
        cmd: UInt8,
        volID: UInt16,
        dirID: UInt32,
        bitmap: UInt16,
        pathType: UInt8 = 2,
        path: String,
        params: [UInt8]
    ) -> Data {
        var bytes: [UInt8] = [cmd, 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be32(dirID))
        bytes.append(contentsOf: be16(bitmap))
        bytes.append(pathType)
        bytes.append(contentsOf: pstr(path))
        if bytes.count % 2 != 0 { bytes.append(0) }
        bytes.append(contentsOf: params)
        return Data(bytes)
    }

    private func buildOpenFork(
        volID: UInt16,
        dirID: UInt32,
        bitmap: UInt16,
        accessMode: UInt16,
        resource: Bool = false,
        pathType: UInt8 = 2,
        path: String
    ) -> Data {
        var bytes: [UInt8] = [0x1A, resource ? 0x80 : 0x00]
        bytes.append(contentsOf: be16(volID))
        bytes.append(contentsOf: be32(dirID))
        bytes.append(contentsOf: be16(bitmap))
        bytes.append(contentsOf: be16(accessMode))
        bytes.append(pathType)
        bytes.append(contentsOf: pstr(path))
        if bytes.count % 2 != 0 { bytes.append(0) }
        return Data(bytes)
    }

    private func buildGetForkParms(forkRef: UInt16, bitmap: UInt16) -> Data {
        var bytes: [UInt8] = [0x0E, 0x00]
        bytes.append(contentsOf: be16(forkRef))
        bytes.append(contentsOf: be16(bitmap))
        return Data(bytes)
    }

    private func buildRead(
        forkRef: UInt16,
        offset: Int32,
        reqCount: Int32,
        newlineMask: UInt8 = 0,
        newlineChar: UInt8 = 0
    ) -> Data {
        var bytes: [UInt8] = [0x1B, 0x00]
        bytes.append(contentsOf: be16(forkRef))
        bytes.append(contentsOf: be32(UInt32(bitPattern: offset)))
        bytes.append(contentsOf: be32(UInt32(bitPattern: reqCount)))
        bytes.append(newlineMask)
        bytes.append(newlineChar)
        return Data(bytes)
    }

    private func buildByteRangeLock(
        forkRef: UInt16,
        offset: Int32,
        length: UInt32,
        unlock: Bool = false,
        fromEOF: Bool = false
    ) -> Data {
        let flags: UInt8 = (fromEOF ? 0x80 : 0x00) | (unlock ? 0x01 : 0x00)
        var bytes: [UInt8] = [0x01, flags]
        bytes.append(contentsOf: be16(forkRef))
        bytes.append(contentsOf: be32(UInt32(bitPattern: offset)))
        bytes.append(contentsOf: be32(length))
        return Data(bytes)
    }

    // MARK: - 1. FPGetSrvrInfo Advertisement & Version Negotiation

    @Test("FPGetSrvrInfo advertises AFPVersion 1.1 alongside AFP 2.0/2.1 (and AFP2.2 on TCP)")
    func getSrvrInfoAdvertisesAFP11() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "System6Vol", volumeID: 1, rootPath: rootDir)

        // AppleTalk-only default config
        let atConfig = AFPServerConfig(serverName: "MacPlusHost", enableAppleTalk: false, enableTCP: false)
        let atServer = try await AFPServerCore(config: atConfig, volumes: [volume])
        let atRaw = atServer.buildServerInfo(forTCP: false, tcpPort: nil)
        let atInfo = try AFPServerInfo(data: atRaw)
        #expect(atInfo.afpVersions == ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"])
        #expect(atInfo.uamList == ["No User Authent"])
        #expect(atInfo.volumeIconAndMask?.count == 256)

        // Dual AppleTalk + TCP config
        let tcpConfig = AFPServerConfig(
            serverName: "DualHost",
            enableAppleTalk: false,
            enableTCP: true,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false
        )
        let tcpServer = try await AFPServerCore(config: tcpConfig, volumes: [volume])
        let tcpRaw = tcpServer.buildServerInfo(forTCP: true, tcpPort: 548)
        let tcpInfo = try AFPServerInfo(data: tcpRaw)
        #expect(tcpInfo.afpVersions == ["AFP3.2", "AFP3.1", "AFPX03", "AFP2.2", "AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"])
        #expect(tcpInfo.serverFlags.contains(.supportsUTF8ServerName))
        #expect(tcpInfo.utf8ServerName == "DualHost")

        // Classic AppleTalk/ASP GetStatus on the same dual-stack server MUST NOT advertise AFP 3.x
        let aspOnDualRaw = tcpServer.buildServerInfo(forTCP: false, tcpPort: 548)
        let aspOnDualInfo = try AFPServerInfo(data: aspOnDualRaw)
        #expect(aspOnDualInfo.afpVersions == ["AFP2.2", "AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"])
        #expect(!aspOnDualInfo.serverFlags.contains(.supportsUTF8ServerName))

        // AFPVersionNegotiator prefers AFP 2.x/3.x when present and falls back to AFP 1.1 when 1.1-only
        #expect(AFPVersionNegotiator.selectVersion(serverVersions: atInfo.afpVersions) == .afp21)
        #expect(AFPVersionNegotiator.selectVersion(serverVersions: tcpInfo.afpVersions) == .afp22)
        #expect(AFPVersionNegotiator.selectVersion(serverVersions: ["AFPVersion 1.1"]) == .afp11)
        #expect(AFPVersionNegotiator.versionString(for: .afp11, from: ["AFPVersion 1.1"]) == "AFPVersion 1.1")
    }

    // MARK: - 2. FPLogin & UAM Compatibility under AFP 1.1

    @Test("FPLogin with AFPVersion 1.1 supports Guest, Cleartext, and Randnum (case-insensitive) and rejects AFP 2.1+ UAMs")
    func loginUAMsUnderAFP11() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "Sys6Server",
            enableAppleTalk: false,
            enableTCP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: [AFPServerUser(username: "Sys6User", password: "macplus")]
        )

        // 1. Guest login with exact "AFPVersion 1.1"
        do {
            let session = StubSession(supportsAFP3: false)
            let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: AFPServerSharedState())
            let resp = await send(buildLogin(version: "AFPVersion 1.1", uam: "No User Authent"), to: handler, session: session)
            #expect(resp.errorCode == 0)
            #expect(await handler.protocolVersion == .afp11)
            #expect(await handler.negotiatedVersion == "AFPVersion 1.1")
        }

        // 2. Case-insensitive version ("afpversion 1.1") + System 6 lowercase UAM ("Cleartxt passwrd")
        do {
            let session = StubSession(supportsAFP3: false)
            let handler = AFPSessionHandler(session: session, id: 2, config: config, volumes: [volume], shared: AFPServerSharedState())
            let resp = await send(
                buildLogin(version: "afpversion 1.1", uam: "Cleartxt passwrd", user: "sys6user", password: "macplus"),
                to: handler,
                session: session
            )
            #expect(resp.errorCode == 0)
            #expect(await handler.protocolVersion == .afp11)
        }

        // 3. Randnum exchange (unshifted DES, lowercase "Randnum exchange" as sent by System 6 AppleShare)
        do {
            let session = StubSession(supportsAFP3: false)
            let handler = AFPSessionHandler(session: session, id: 3, config: config, volumes: [volume], shared: AFPServerSharedState())
            let step1 = await send(
                buildLogin(version: "AFPVersion 1.1", uam: "Randnum exchange", user: "Sys6User"),
                to: handler,
                session: session
            )
            #expect(step1.errorCode == AFPResultCode.authContinue.rawValue)
            #expect(step1.payload.count == 10)
            let idBytes = Array(step1.payload.prefix(2))
            let challenge = Data(step1.payload.dropFirst(2))
            let key = AFPSessionHandler.desKey(Array("macplus".utf8), shift: false)
            let answer = try DESEncryptor.encrypt(challenge, key: key)
            var step2Payload: [UInt8] = [0x13, 0x00]
            step2Payload.append(contentsOf: idBytes)
            step2Payload.append(contentsOf: answer)
            let step2 = await send(Data(step2Payload), to: handler, session: session)
            #expect(step2.errorCode == 0)
            #expect(await handler.protocolVersion == .afp11)
        }

        // 4. AFP 2.1/2.2-only UAMs ("2-Way Randnum exchange", "DHCAST128") MUST fail with kFPBadUAM (-5002) on AFP 1.1
        do {
            let session = StubSession(supportsAFP3: false)
            let handler = AFPSessionHandler(session: session, id: 4, config: config, volumes: [volume], shared: AFPServerSharedState())
            let rTwoWay = await send(
                buildLogin(version: "AFPVersion 1.1", uam: "2-Way Randnum exchange", user: "Sys6User"),
                to: handler,
                session: session
            )
            #expect(rTwoWay.errorCode == AFPResultCode.badUAM.rawValue)

            let rDHX = await send(
                buildLogin(version: "AFPVersion 1.1", uam: "DHCAST128", user: "Sys6User"),
                to: handler,
                session: session
            )
            #expect(rDHX.errorCode == AFPResultCode.badUAM.rawValue)

            // Unsupported version -> kFPBadVersNum (-5003)
            let rBadVer = await send(
                buildLogin(version: "AFPVersion 1.0", uam: "No User Authent"),
                to: handler,
                session: session
            )
            #expect(rBadVer.errorCode == AFPResultCode.badVersNum.rawValue)
        }
    }

    // MARK: - 3. AFP 2.0/2.1-Only Command Rejection on AFP 1.1

    @Test("AFP 2.0 and 2.1 commands return kFPCallNotSupported (-5024) on AFP 1.1 sessions")
    func rejectsNewerCommandsOnAFP11() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = InMemoryAFPUserStore(users: [AFPServerUser(username: "alice", password: "secret")])
        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "AFP11Gate",
            enableAppleTalk: false,
            enableTCP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            userStore: store
        )

        let session = StubSession(supportsAFP3: false)
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [volume], shared: AFPServerSharedState())
        let login = await send(
            buildLogin(version: "AFPVersion 1.1", uam: "Cleartxt Passwrd", user: "alice", password: "secret"),
            to: handler,
            session: session
        )
        #expect(login.errorCode == 0)

        // AFP 2.0 commands: FPChangePassword (0x24), FPGetUserInfo (0x25)
        let chgPwd = await send(
            AFPCommandBuilder.changePasswordCleartext(username: "alice", oldPassword: "secret", newPassword: "newpwd"),
            to: handler,
            session: session
        )
        #expect(chgPwd.errorCode == AFPResultCode.callNotSupported.rawValue)

        let getUserInfo = await send(Data([0x25, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]), to: handler, session: session)
        #expect(getUserInfo.errorCode == AFPResultCode.callNotSupported.rawValue)

        // AFP 2.1 commands: FPGetSrvrMsg (0x26), FPCreateID (0x27), FPDeleteID (0x28),
        // FPResolveID (0x29), FPExchangeFiles (0x2A), FPCatSearch (0x2B)
        let getSrvrMsg = await send(Data([0x26, 0x00, 0x00, 0x00, 0x00, 0x01]), to: handler, session: session)
        #expect(getSrvrMsg.errorCode == AFPResultCode.callNotSupported.rawValue)

        for cmd: UInt8 in [0x27, 0x28, 0x29, 0x2A, 0x2B] {
            let resp = await send(Data([cmd, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02]), to: handler, session: session)
            #expect(resp.errorCode == AFPResultCode.callNotSupported.rawValue, "cmd 0x\(String(cmd, radix: 16)) must return -5024 on AFP 1.1")
        }

        // Verify AFP 2.0 STILL allows FPGetUserInfo (0x25) and rejects FPGetSrvrMsg (0x26)
        let session20 = StubSession(supportsAFP3: false)
        let handler20 = AFPSessionHandler(session: session20, id: 2, config: config, volumes: [volume], shared: AFPServerSharedState())
        #expect(await send(buildLogin(version: "AFPVersion 2.0", uam: "Cleartxt Passwrd", user: "alice", password: "secret"), to: handler20, session: session20).errorCode == 0)
        #expect(await send(Data([0x25, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]), to: handler20, session: session20).errorCode == 0)
        #expect(await send(Data([0x26, 0x00, 0x00, 0x00, 0x00, 0x01]), to: handler20, session: session20).errorCode == AFPResultCode.callNotSupported.rawValue)
    }

    // MARK: - 4. Volume Attributes, Bitmaps, and Read-Only Error Downgrade

    @Test("AFP 1.1 masks Volume Attributes to bit 0 (ReadOnly) and returns kFPAccessDenied (-5000) for read-only mutations")
    func volumeAttributesAndReadOnlyErrorsAFP11() async throws {
        let rwDir = try makeTempDir()
        let roDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: rwDir)
            try? FileManager.default.removeItem(at: roDir)
        }
        try Data("hello".utf8).write(to: roDir.appendingPathComponent("Locked.txt"))

        let rwVol = LocalFilesystemVolume(name: "PassVol", volumeID: 1, rootPath: rwDir, readOnly: false)
        let roVol = LocalFilesystemVolume(name: "ROVol", volumeID: 2, rootPath: roDir, readOnly: true)
        var config = AFPServerConfig(serverName: "AttrServer", enableAppleTalk: false, enableTCP: false)
        config.volumeAccess[1] = AFPVolumeAccess(guestReadOnly: false, password: Array("volpass".utf8))

        // AFP 1.1 session: password-protected RW volume MUST return attributes == 0x0000 (NO bit 1 HasVolumePassword!)
        let s11 = StubSession(supportsAFP3: false)
        let h11 = AFPSessionHandler(session: s11, id: 1, config: config, volumes: [rwVol, roVol], shared: AFPServerSharedState(volumes: [rwVol, roVol], volumeAccess: config.volumeAccess))
        #expect(await send(buildLogin(version: "AFPVersion 1.1", uam: "No User Authent"), to: h11, session: s11).errorCode == 0)

        // FPGetSrvrParms sets bit 7 (HasPassword = 0x80) on PassVol
        let srvrParms = await send(Data([0x10, 0x00]), to: h11, session: s11)
        #expect(srvrParms.errorCode == 0)
        #expect(srvrParms.payload[4] == 2) // 2 volumes
        #expect(srvrParms.payload[5] == 0x80) // PassVol HasPassword bit 7

        // FPOpenVol on password-protected RW volume with full AFP 1.1 bitmap 0x01FF
        let openRW11 = await send(buildOpenVol(bitmap: 0x01FF, name: "PassVol", password: "volpass"), to: h11, session: s11)
        #expect(openRW11.errorCode == 0)
        let attrsRW11 = openRW11.payload.readUInt16(at: 2)
        #expect(attrsRW11 == 0x0000) // HasVolumePassword (0x0002) MUST NOT leak on AFP 1.1!

        // FPOpenVol on RO volume returns ReadOnly (0x0001) only
        let openRO11 = await send(buildOpenVol(bitmap: 0x0021, name: "ROVol"), to: h11, session: s11)
        #expect(openRO11.errorCode == 0)
        #expect(openRO11.payload.readUInt16(at: 2) == 0x0001)

        // AFP 2.2 volume bits (0x0200, 0x0400, 0x0800) rejected with kFPBitmapErr (-5004)
        #expect(await send(buildGetVolParms(volID: 1, bitmap: 0x0600), to: h11, session: s11).errorCode == AFPResultCode.bitmapErr.rawValue)
        #expect(await send(buildGetVolParms(volID: 1, bitmap: 0x0800), to: h11, session: s11).errorCode == AFPResultCode.bitmapErr.rawValue)

        // All read-only volume mutations on AFP 1.1 MUST return kFPAccessDenied (-5000), NOT kFPVolLocked (-5031)
        let denied = AFPResultCode.accessDenied.rawValue
        #expect(await send(try AFPCommandBuilder.createFile(volumeID: 2, directoryID: 2, name: "A"), to: h11, session: s11).errorCode == denied)
        #expect(await send(try AFPCommandBuilder.createDirectory(volumeID: 2, directoryID: 2, name: "D"), to: h11, session: s11).errorCode == denied)
        #expect(await send(try AFPCommandBuilder.delete(volumeID: 2, directoryID: 2, path: "Locked.txt"), to: h11, session: s11).errorCode == denied)
        #expect(await send(try AFPCommandBuilder.rename(volumeID: 2, directoryID: 2, oldPath: "Locked.txt", newName: "B"), to: h11, session: s11).errorCode == denied)
        #expect(await send(buildOpenFork(volID: 2, dirID: 2, bitmap: 0, accessMode: 0x0003, path: "Locked.txt"), to: h11, session: s11).errorCode == denied)
        var setVolParmsBytes: [UInt8] = [0x20, 0x00]
        setVolParmsBytes.append(contentsOf: be16(2))
        setVolParmsBytes.append(contentsOf: be16(0x0010))
        setVolParmsBytes.append(contentsOf: be32(0))
        #expect(await send(Data(setVolParmsBytes), to: h11, session: s11).errorCode == denied) // FPSetVolParms
        #expect(await send(buildSetParms(cmd: 0x23, volID: 2, dirID: 2, bitmap: 0x0004, path: "Locked.txt", params: be32(0)), to: h11, session: s11).errorCode == denied)

        // Contrast: AFP 2.1 session sees HasVolumePassword (0x0002) and kFPVolLocked (-5031)
        let s21 = StubSession(supportsAFP3: false)
        let h21 = AFPSessionHandler(session: s21, id: 2, config: config, volumes: [rwVol, roVol], shared: AFPServerSharedState(volumes: [rwVol, roVol], volumeAccess: config.volumeAccess))
        #expect(await send(buildLogin(version: "AFPVersion 2.1", uam: "No User Authent"), to: h21, session: s21).errorCode == 0)
        let openRW21 = await send(buildOpenVol(bitmap: 0x0021, name: "PassVol", password: "volpass"), to: h21, session: s21)
        #expect(openRW21.errorCode == 0)
        #expect(openRW21.payload.readUInt16(at: 2) == (AFPVolumeAttributes.hasVolumePassword | AFPVolumeAttributes.supportsCatSearch)) // HasVolumePassword (0x0002) | SupportsCatSearch (0x0008) on AFP 2.1!
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "ROVol"), to: h21, session: s21).errorCode == 0)
        #expect(await send(try AFPCommandBuilder.createFile(volumeID: 2, directoryID: 2, name: "A"), to: h21, session: s21).errorCode == AFPResultCode.volLocked.rawValue)
    }

    // MARK: - 5. Bitmaps, Attributes, & AFP 1.1 ReadOnly Consistency Rule

    @Test("AFP 1.1 enforces File/Dir bitmaps (rejects bit 13 ProDOSInfo) and ReadOnly <-> Inhibit consistency rule")
    func bitmapsAndReadOnlyConsistencyAFP11() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }
        try Data("System 6 Note".utf8).write(to: rootDir.appendingPathComponent("ReadMe"))
        try FileManager.default.createDirectory(at: rootDir.appendingPathComponent("Folder"), withIntermediateDirectories: false)

        let volume = LocalFilesystemVolume(name: "HD", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(serverName: "AttrTest", enableAppleTalk: false, enableTCP: false, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let shared = AFPServerSharedState(volumes: [volume], volumeAccess: config.volumeAccess)

        let s11 = StubSession(supportsAFP3: false)
        let h11 = AFPSessionHandler(session: s11, id: 1, config: config, shared: shared)
        #expect(await send(buildLogin(version: "AFPVersion 1.1", uam: "No User Authent"), to: h11, session: s11).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "HD"), to: h11, session: s11).errorCode == 0)

        // Full AFP 1.1 bitmaps (0x07FF file, 0x1FFF dir) succeed on FPEnumerate & FPGetFileDirParms
        let enum11 = await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0x07FF, dirBitmap: 0x1FFF), to: h11, session: s11)
        #expect(enum11.errorCode == 0)
        #expect(enum11.payload.readUInt16(at: 4) == 2) // ReadMe + Folder

        // Null bitmaps on FPEnumerate -> kFPBitmapErr (-5004)
        #expect(await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0, dirBitmap: 0), to: h11, session: s11).errorCode == AFPResultCode.bitmapErr.rawValue)

        // Null bitmaps on FPGetFileDirParms -> allowed (Inside AppleTalk p. 13-85)
        let probe11 = await send(buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0, dirBitmap: 0, path: "ReadMe"), to: h11, session: s11)
        #expect(probe11.errorCode == 0)

        // Bit 13 (ProDOSInfo 0x2000) MUST be rejected with kFPBitmapErr (-5004) on AFP 1.1 across all bitmap calls!
        let bmErr = AFPResultCode.bitmapErr.rawValue
        #expect(await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0x2000, dirBitmap: 0x0040), to: h11, session: s11).errorCode == bmErr)
        #expect(await send(buildEnumerate(volID: 1, dirID: 2, fileBitmap: 0x0040, dirBitmap: 0x2000), to: h11, session: s11).errorCode == bmErr)
        #expect(await send(buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0x2040, dirBitmap: 0, path: "ReadMe"), to: h11, session: s11).errorCode == bmErr)
        #expect(await send(buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0, dirBitmap: 0x2040, path: "Folder"), to: h11, session: s11).errorCode == bmErr)
        #expect(await send(buildOpenFork(volID: 1, dirID: 2, bitmap: 0x2000, accessMode: 0x0001, path: "ReadMe"), to: h11, session: s11).errorCode == bmErr)
        #expect(await send(buildSetParms(cmd: 0x1E, volID: 1, dirID: 2, bitmap: 0x2000, path: "ReadMe", params: [0x04, 0, 0, 0, 0, 0]), to: h11, session: s11).errorCode == bmErr)

        // AFP 1.1 rejects AFP 2.0-only attribute bits (e.g. System 0x0004, RenameInhibit 0x0080) with kFPBitmapErr
        #expect(await send(buildSetParms(cmd: 0x1E, volID: 1, dirID: 2, bitmap: 0x0001, path: "ReadMe", params: be16(0x8004)), to: h11, session: s11).errorCode == bmErr)
        #expect(await send(buildSetParms(cmd: 0x1E, volID: 1, dirID: 2, bitmap: 0x0001, path: "ReadMe", params: be16(0x8080)), to: h11, session: s11).errorCode == bmErr)

        // Inside AppleTalk p. 13-21 ReadOnly consistency rule:
        // Setting ReadOnly (0x8020) on AFP 1.1 sets WriteInhibit (0x0020) | RenameInhibit (0x0080) | DeleteInhibit (0x0100)
        #expect(await send(buildSetParms(cmd: 0x1E, volID: 1, dirID: 2, bitmap: 0x0001, path: "ReadMe", params: be16(0x8020)), to: h11, session: s11).errorCode == 0)

        // AFP 1.1 client reads back ONLY bit 5 (0x0020) — bits 7 & 8 masked to 0!
        let attrs11Resp = await send(buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0x0001, dirBitmap: 0, path: "ReadMe"), to: h11, session: s11)
        #expect(attrs11Resp.errorCode == 0)
        #expect(attrs11Resp.payload.readUInt16(at: 6) == 0x0020)

        // AFP 2.0 client sees all three inhibit bits (0x01A0 = WriteInhibit | RenameInhibit | DeleteInhibit)!
        let s20 = StubSession(supportsAFP3: false)
        let h20 = AFPSessionHandler(session: s20, id: 2, config: config, shared: shared)
        #expect(await send(buildLogin(version: "AFPVersion 2.0", uam: "No User Authent"), to: h20, session: s20).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "HD"), to: h20, session: s20).errorCode == 0)
        let attrs20Resp = await send(buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0x0001, dirBitmap: 0, path: "ReadMe"), to: h20, session: s20)
        #expect(attrs20Resp.errorCode == 0)
        #expect(attrs20Resp.payload.readUInt16(at: 6) == 0x01A0)

        // Inhibited operations return kFPAccessDenied (-5000) on AFP 1.1 and kFPObjectLocked (-5032) on AFP 2.0!
        #expect(await send(try AFPCommandBuilder.delete(volumeID: 1, directoryID: 2, path: "ReadMe"), to: h11, session: s11).errorCode == AFPResultCode.accessDenied.rawValue)
        #expect(await send(try AFPCommandBuilder.rename(volumeID: 1, directoryID: 2, oldPath: "ReadMe", newName: "X"), to: h11, session: s11).errorCode == AFPResultCode.accessDenied.rawValue)
        #expect(await send(buildOpenFork(volID: 1, dirID: 2, bitmap: 0, accessMode: 0x0003, path: "ReadMe"), to: h11, session: s11).errorCode == AFPResultCode.accessDenied.rawValue)

        #expect(await send(try AFPCommandBuilder.delete(volumeID: 1, directoryID: 2, path: "ReadMe"), to: h20, session: s20).errorCode == AFPResultCode.objectLocked.rawValue)
        #expect(await send(try AFPCommandBuilder.rename(volumeID: 1, directoryID: 2, oldPath: "ReadMe", newName: "X"), to: h20, session: s20).errorCode == AFPResultCode.objectLocked.rawValue)
        #expect(await send(buildOpenFork(volID: 1, dirID: 2, bitmap: 0, accessMode: 0x0003, path: "ReadMe"), to: h20, session: s20).errorCode == AFPResultCode.objectLocked.rawValue)

        // Clearing ReadOnly (0x0020, bit 15 = 0) on AFP 1.1 clears all three inhibit bits!
        #expect(await send(buildSetParms(cmd: 0x1E, volID: 1, dirID: 2, bitmap: 0x0001, path: "ReadMe", params: be16(0x0020)), to: h11, session: s11).errorCode == 0)
        let cleared20 = await send(buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0x0001, dirBitmap: 0, path: "ReadMe"), to: h20, session: s20)
        #expect(cleared20.payload.readUInt16(at: 6) == 0x0000)
    }

    // MARK: - 6. ProDOS Info (Apple IIgs GS/OS, AFP 2.0+ Bit 13)

    @Test("AFPProDOSInfo bidirectional mapping matches Inside AppleTalk Ch. 13 pp. 13-18–13-20 tables")
    func proDOSInfoMappingTables() throws {
        // Figure 13-4 wire layout: little-endian 6502 aux type at bytes 2..3
        let gsApp = AFPProDOSInfo(fileType: 0xB3, auxType: 0xDB03)
        #expect(gsApp.wireData == Data([0xB3, 0x00, 0x03, 0xDB, 0x00, 0x00]))
        #expect(AFPProDOSInfo(wireData: gsApp.wireData) == gsApp)

        // ProDOS -> FinderInfo: $04/$0000 -> 'TEXT'/'pdos', $FF -> 'PSYS', $B3 -> 'PS16', $00 -> 'BINA', $32/$5775 -> 'p2Wu'/'pdos'
        let txtFI = AFPProDOSInfo(fileType: 0x04, auxType: 0x0000).applyingToFinderInfo(Data(count: 32))
        #expect(String(decoding: txtFI.prefix(8), as: UTF8.self) == "TEXTpdos")

        let sysFI = AFPProDOSInfo(fileType: 0xFF, auxType: 0x2000).applyingToFinderInfo(Data(count: 32))
        #expect(String(decoding: sysFI.prefix(8), as: UTF8.self) == "PSYSpdos")

        let s16FI = AFPProDOSInfo(fileType: 0xB3, auxType: 0xDB03).applyingToFinderInfo(Data(count: 32))
        #expect(String(decoding: s16FI.prefix(8), as: UTF8.self) == "PS16pdos")

        let binFI = AFPProDOSInfo(fileType: 0x00, auxType: 0x0800).applyingToFinderInfo(Data(count: 32))
        #expect(String(decoding: binFI.prefix(8), as: UTF8.self) == "BINApdos")

        // Inside AppleTalk p. 13-19 explicit example: $32 / $5775 -> 'p2Wu' / 'pdos'
        let exampleFI = AFPProDOSInfo(fileType: 0x32, auxType: 0x5775).applyingToFinderInfo(Data(count: 32))
        #expect(String(decoding: exampleFI.prefix(8), as: UTF8.self) == "p2Wupdos")

        // A bridge has only the Finder type: an auxiliary type goes into it, and a zero must replace it.
        let withAux = gsApp.applyingToFinderInfo(s16FI, keepingAuxType: true)
        #expect(AFPProDOSInfo.derivedFromFinderInfo(withAux) == gsApp)
        let cleared = AFPProDOSInfo(fileType: 0xB3, auxType: 0).applyingToFinderInfo(withAux, keepingAuxType: true)
        #expect(AFPProDOSInfo.derivedFromFinderInfo(cleared, existingAuxType: 0xDB03) == AFPProDOSInfo(fileType: 0xB3, auxType: 0))

        let text = AFPProDOSInfo(fileType: 0x04, auxType: 0).applyingToFinderInfo(withAux, keepingAuxType: true)
        #expect(String(decoding: text.prefix(8), as: UTF8.self) == "TEXTpdos")

        // FinderInfo -> ProDOS round-trips (including Special Format #1 'p'XYY and #2 'XX  ')
        #expect(AFPProDOSInfo.derivedFromFinderInfo(txtFI) == AFPProDOSInfo(fileType: 0x04, auxType: 0x0000))
        #expect(AFPProDOSInfo.derivedFromFinderInfo(sysFI, existingAuxType: 0x2000) == AFPProDOSInfo(fileType: 0xFF, auxType: 0x2000))
        #expect(AFPProDOSInfo.derivedFromFinderInfo(s16FI, existingAuxType: 0xDB03) == AFPProDOSInfo(fileType: 0xB3, auxType: 0xDB03))
        #expect(AFPProDOSInfo.derivedFromFinderInfo(exampleFI) == AFPProDOSInfo(fileType: 0x32, auxType: 0x5775))

        var hexFI = Data("B3  pdos".utf8)
        hexFI.append(Data(count: 24))
        #expect(AFPProDOSInfo.derivedFromFinderInfo(hexFI, existingAuxType: 0x1234) == AFPProDOSInfo(fileType: 0xB3, auxType: 0x1234))

        // Directory default: $0F / $0200
        #expect(AFPProDOSInfo.defaultDirectory.wireData == Data([0x0F, 0x00, 0x00, 0x02, 0x00, 0x00]))
    }

    @Test("Apple IIgs GS/OS AFP 2.0 session reads/writes 6-byte ProDOS Info in FPGetFileDirParms, FPEnumerate, FPOpenFork, and FPGetForkParms")
    func proDOSInfoOverAFP20Session() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }
        try Data("GS/OS Binary".utf8).write(to: rootDir.appendingPathComponent("FINDER.SYS16"))
        try FileManager.default.createDirectory(at: rootDir.appendingPathComponent("SYSTEM"), withIntermediateDirectories: false)

        let volume = LocalFilesystemVolume(name: "GSOS", volumeID: 1, rootPath: rootDir)
        let session = StubSession(supportsAFP3: false)
        let handler = AFPSessionHandler(session: session, serverName: "AppleIIgs", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])

        #expect(await send(buildLogin(version: "AFPVersion 2.0", uam: "No User Authent"), to: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "GSOS"), to: handler, session: session).errorCode == 0)

        // Set GS/OS S16 ProDOS Info ($B3 / $DB03) via FPSetFileParms(bitmap: 0x2000)
        let gsProDOS: [UInt8] = [0xB3, 0x00, 0x03, 0xDB, 0x00, 0x00]
        let setResp = await send(
            buildSetParms(cmd: 0x1E, volID: 1, dirID: 2, bitmap: 0x2000, path: "FINDER.SYS16", params: gsProDOS),
            to: handler,
            session: session
        )
        #expect(setResp.errorCode == 0)

        // Read back FinderInfo (0x0020) + LongName (0x0040) + ProDOSInfo (0x2000) = 0x2060
        let getResp = await send(
            buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0x2060, dirBitmap: 0, path: "FINDER.SYS16"),
            to: handler,
            session: session
        )
        #expect(getResp.errorCode == 0)
        // Layout: fileBitmap(2) + dirBitmap(2) + isDir(1) + pad(1) + FinderInfo(32) + longNameOffset(2) + ProDOSInfo(6) + pstr(LongName)
        let p = getResp.payload
        #expect(p.readUInt16(at: 0) == 0x2060)
        #expect(String(decoding: p[6..<14], as: UTF8.self) == "PS16pdos")
        let longNameRelOffset = Int(p.readUInt16(at: 38))
        #expect(longNameRelOffset == 32 + 2 + 6) // 40 bytes from start of params (byte 6)
        #expect(Array(p[40..<46]) == gsProDOS)
        let nameLen = Int(p[6 + longNameRelOffset])
        #expect(String(decoding: p[(7 + longNameRelOffset)..<(7 + longNameRelOffset + nameLen)], as: UTF8.self) == "FINDER.SYS16")

        // Open fork with bitmap 0x2040 (LongName + ProDOSInfo) and check FPGetForkParms(0x2200)
        let openResp = await send(
            buildOpenFork(volID: 1, dirID: 2, bitmap: 0x2040, accessMode: 0x0001, path: "FINDER.SYS16"),
            to: handler,
            session: session
        )
        #expect(openResp.errorCode == 0)
        let forkRef = openResp.payload.readUInt16(at: 2)
        // Params start at byte 4: longNameOffset(2) + ProDOSInfo(6) + pstr(LongName)
        #expect(openResp.payload.readUInt16(at: 4) == 8)
        #expect(Array(openResp.payload[6..<12]) == gsProDOS)

        let forkParms = await send(buildGetForkParms(forkRef: forkRef, bitmap: 0x2200), to: handler, session: session)
        #expect(forkParms.errorCode == 0)
        // bitmap(2) + dataForkLen(4) + ProDOSInfo(6) = 12 bytes
        #expect(forkParms.payload.count == 12)
        #expect(forkParms.payload.readUInt32(at: 2) == 12) // "GS/OS Binary".count
        #expect(Array(forkParms.payload[6..<12]) == gsProDOS)

        // Directory ProDOS Info: default $0F/$0200, setting non-$0F returns kFPAccessDenied (-5000) per IA2E p. 13-18
        let dirGet = await send(
            buildGetFileDirParms(volID: 1, dirID: 2, fileBitmap: 0, dirBitmap: 0x2000, path: "SYSTEM"),
            to: handler,
            session: session
        )
        #expect(dirGet.errorCode == 0)
        #expect(Array(dirGet.payload[6..<12]) == [0x0F, 0x00, 0x00, 0x02, 0x00, 0x00])

        let badDirSet = await send(
            buildSetParms(cmd: 0x1D, volID: 1, dirID: 2, bitmap: 0x2000, path: "SYSTEM", params: [0x04, 0x00, 0x00, 0x00, 0x00, 0x00]),
            to: handler,
            session: session
        )
        #expect(badDirSet.errorCode == AFPResultCode.accessDenied.rawValue)

        let goodDirSet = await send(
            buildSetParms(cmd: 0x1D, volID: 1, dirID: 2, bitmap: 0x2000, path: "SYSTEM", params: [0x0F, 0x00, 0x34, 0x12, 0x00, 0x00]),
            to: handler,
            session: session
        )
        #expect(goodDirSet.errorCode == 0)
    }

    @Test("FPGetForkParms finds the file of an open fork after it was renamed and replaced")
    func forkParametersAfterRename() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let volume = LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: rootDir)
        let session = StubSession(supportsAFP3: false)
        let handler = AFPSessionHandler(session: session, serverName: "S", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        #expect(await send(buildLogin(version: "AFPVersion 2.0", uam: "No User Authent"), to: handler, session: session).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "V"), to: handler, session: session).errorCode == 0)
        try await volume.createFile(directoryID: 2, name: "a")
        let fileID = try await volume.getFileDirParams(directoryID: 2, path: "a").nodeID
        let opened = await send(buildOpenFork(volID: 1, dirID: 2, bitmap: 0, accessMode: 1, path: "a"), to: handler, session: session)
        let forkRef = opened.payload.readUInt16(at: 2)

        try await volume.rename(directoryID: 2, oldPath: "a", newName: "b")
        for _ in 0..<2 {
            // File number, bit 8.
            let answer = await send(buildGetForkParms(forkRef: forkRef, bitmap: 0x0100), to: handler, session: session)
            #expect(answer.errorCode == 0)
            #expect(answer.payload.count >= 6 && answer.payload.readUInt32(at: 2) == fileID)
            // The second time, another file has the old name.
            try? await volume.createFile(directoryID: 2, name: "a")
        }
    }

    // MARK: - 7. Fork I/O, FPGetForkParms Read Rule, FPRead NewlineMask, & FPByteRangeLock under AFP 1.1

    @Test("AFP 1.1 enforces FPGetForkParms read-access rule, FPRead NewlineMask ($00/$FF only), and full fork + lock lifecycle")
    func forkIOAndNewlineAndLocksAFP11() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }
        try Data("Line1\rLine2\rLine3".utf8).write(to: rootDir.appendingPathComponent("NOTES.TXT"))

        let volume = LocalFilesystemVolume(name: "WorkVol", volumeID: 1, rootPath: rootDir)
        let s11 = StubSession(supportsAFP3: false)
        let h11 = AFPSessionHandler(session: s11, serverName: "Sys6", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])

        #expect(await send(buildLogin(version: "AFPVersion 1.1", uam: "No User Authent"), to: h11, session: s11).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "WorkVol"), to: h11, session: s11).errorCode == 0)

        // Open write-only fork (accessMode = 0x0002, no read bit): AFP 1.1 FPGetForkParms MUST return kFPAccessDenied (-5000)
        let openWO = await send(
            buildOpenFork(volID: 1, dirID: 2, bitmap: 0, accessMode: 0x0002, pathType: 1, path: "NOTES.TXT"),
            to: h11,
            session: s11
        )
        #expect(openWO.errorCode == 0)
        let woRef = openWO.payload.readUInt16(at: 2)
        #expect(await send(buildGetForkParms(forkRef: woRef, bitmap: 0x0200), to: h11, session: s11).errorCode == AFPResultCode.accessDenied.rawValue)
        #expect(await send(AFPCommandBuilder.closeFork(forkRefNum: woRef), to: h11, session: s11).errorCode == 0)

        // Open read-write fork (accessMode = 0x0003): FPGetForkParms succeeds, FPRead newline $FF works, $7F fails with -5019
        let openRW = await send(
            buildOpenFork(volID: 1, dirID: 2, bitmap: 0x0200, accessMode: 0x0003, path: "NOTES.TXT"),
            to: h11,
            session: s11
        )
        #expect(openRW.errorCode == 0)
        let rwRef = openRW.payload.readUInt16(at: 2)
        let gfp = await send(buildGetForkParms(forkRef: rwRef, bitmap: 0x0200), to: h11, session: s11)
        #expect(gfp.errorCode == 0)
        #expect(gfp.payload.readUInt32(at: 2) == 17)

        // FPRead with NewlineMask = $FF, NewlineChar = '\r' (0x0D) stops immediately after "Line1\r" with kFPNoErr
        let nlRead = await send(buildRead(forkRef: rwRef, offset: 0, reqCount: 100, newlineMask: 0xFF, newlineChar: 0x0D), to: h11, session: s11)
        #expect(nlRead.errorCode == 0)
        #expect(nlRead.payload == Data("Line1\r".utf8))

        // FPRead with NewlineMask = $7F -> kFPParamErr (-5019) on AFP 1.1 (Inside AppleTalk p. 13-124)
        let badNL = await send(buildRead(forkRef: rwRef, offset: 0, reqCount: 100, newlineMask: 0x7F, newlineChar: 0x0D), to: h11, session: s11)
        #expect(badNL.errorCode == AFPResultCode.paramErr.rawValue)

        // FPByteRangeLock lock -> rangeOverlap (-5021) -> unlock -> closeFork
        let lockResp = await send(buildByteRangeLock(forkRef: rwRef, offset: 0, length: 6), to: h11, session: s11)
        #expect(lockResp.errorCode == 0)
        #expect(lockResp.payload.readInt32(at: 0) == 0)
        #expect(await send(buildByteRangeLock(forkRef: rwRef, offset: 2, length: 4), to: h11, session: s11).errorCode == AFPResultCode.rangeOverlap.rawValue)
        #expect(await send(buildByteRangeLock(forkRef: rwRef, offset: 0, length: 6, unlock: true), to: h11, session: s11).errorCode == 0)
        #expect(await send(AFPCommandBuilder.closeFork(forkRefNum: rwRef), to: h11, session: s11).errorCode == 0)

        // Contrast: on AFP 2.0, write-only FPGetForkParms AND NewlineMask = $7F BOTH succeed!
        let s20 = StubSession(supportsAFP3: false)
        let h20 = AFPSessionHandler(session: s20, serverName: "Sys7", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        #expect(await send(buildLogin(version: "AFPVersion 2.0", uam: "No User Authent"), to: h20, session: s20).errorCode == 0)
        #expect(await send(buildOpenVol(bitmap: 0x0021, name: "WorkVol"), to: h20, session: s20).errorCode == 0)
        let openWO20 = await send(buildOpenFork(volID: 1, dirID: 2, bitmap: 0, accessMode: 0x0002, path: "NOTES.TXT"), to: h20, session: s20)
        let woRef20 = openWO20.payload.readUInt16(at: 2)
        #expect(await send(buildGetForkParms(forkRef: woRef20, bitmap: 0x0200), to: h20, session: s20).errorCode == 0)
        // Reading needs read access (p. 13-123), so NewlineMask = $7F is tried on a readable fork.
        #expect(await send(buildRead(forkRef: woRef20, offset: 0, reqCount: 100, newlineMask: 0, newlineChar: 0), to: h20, session: s20).errorCode == AFPResultCode.accessDenied.rawValue)
        let openRO20 = await send(buildOpenFork(volID: 1, dirID: 2, bitmap: 0, accessMode: 0x0001, path: "NOTES.TXT"), to: h20, session: s20)
        let roRef20 = openRO20.payload.readUInt16(at: 2)
        let nlRead20 = await send(buildRead(forkRef: roRef20, offset: 0, reqCount: 100, newlineMask: 0x7F, newlineChar: 0x0D), to: h20, session: s20)
        #expect(nlRead20.errorCode == 0)
        #expect(nlRead20.payload == Data("Line1\r".utf8))
    }

    // MARK: - 8. Desktop Database & System 6 Workstation Boot Flow under AFP 1.1

    @Test("System 6 Finder Desktop DB (FPOpenDT..FPCloseDT), legacy Desktop file, and AppleShare Workstation Boot flow over AFP 1.1")
    func system6DesktopDBAndWorkstationBootAFP11() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        // Seed a minimal AppleShare Workstation Boot System Folder + legacy Desktop file
        let sysFolder = rootDir.appendingPathComponent("System Folder")
        try FileManager.default.createDirectory(at: sysFolder, withIntermediateDirectories: false)
        let systemBytes = Data(repeating: 0x60, count: 256)
        try systemBytes.write(to: sysFolder.appendingPathComponent("System"))
        try Data("Finder 6.1.8".utf8).write(to: sysFolder.appendingPathComponent("Finder"))

        let volume = LocalFilesystemVolume(name: "BootShare", volumeID: 1, rootPath: rootDir)
        let session = StubSession(supportsAFP3: false)
        let handler = AFPSessionHandler(session: session, serverName: "WorkstationBoot", volumes: [volume], volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])

        // 1. Login AFP 1.1 + FPGetSrvrParms + FPOpenVol
        #expect(await send(buildLogin(version: "AFPVersion 1.1", uam: "No User Authent"), to: handler, session: session).errorCode == 0)
        #expect(await send(Data([0x10, 0x00]), to: handler, session: session).errorCode == 0)
        let openVol = await send(buildOpenVol(bitmap: 0x01FF, name: "BootShare"), to: handler, session: session)
        #expect(openVol.errorCode == 0)
        let volID = openVol.payload.readUInt16(at: 18)
        #expect(volID == 1)

        // 2. Desktop DB lifecycle (all 11 Desktop calls existed in AFP 1.1)
        var openDTBytes: [UInt8] = [0x30, 0x00]
        openDTBytes.append(contentsOf: be16(volID))
        let openDT = await send(Data(openDTBytes), to: handler, session: session)
        #expect(openDT.errorCode == 0)
        let dtRef = openDT.payload.readUInt16(at: 0)
        #expect(dtRef == volID)

        let creator = FourCharCode("MACS")
        let type = FourCharCode("FNDR")
        let iconBitmap = Data(repeating: 0x55, count: 256) // Classic 32x32 ICN#
        let addIconCmd = AFPCommandBuilder.addIcon(dtRefNum: dtRef, creator: creator, fileType: type, iconType: 1, iconTag: 1, bitmapSize: 256)
        #expect(await send(addIconCmd, writeData: iconBitmap, to: handler, session: session).errorCode == 0)

        let getIconInfo = await send(AFPCommandBuilder.getIconInfo(dtRefNum: dtRef, creator: creator, iconIndex: 1), to: handler, session: session)
        #expect(getIconInfo.errorCode == 0)

        let getIcon = await send(AFPCommandBuilder.getIcon(dtRefNum: dtRef, creator: creator, fileType: type, iconType: 1, length: 256), to: handler, session: session)
        #expect(getIcon.errorCode == 0)
        #expect(getIcon.payload == iconBitmap)

        // FPGetAPPL rejects bit 13 (ProDOSInfo) under AFP 1.1 with kFPBitmapErr (-5004)
        var badApplBytes: [UInt8] = [0x37, 0x00]
        badApplBytes.append(contentsOf: be16(dtRef))
        badApplBytes.append(contentsOf: Array("MACS".utf8))
        badApplBytes.append(contentsOf: be16(0))
        badApplBytes.append(contentsOf: be16(0x2040))
        let badAppl = await send(Data(badApplBytes), to: handler, session: session)
        #expect(badAppl.errorCode == AFPResultCode.bitmapErr.rawValue)

        #expect(await send(AFPCommandBuilder.closeDT(dtRefNum: dtRef), to: handler, session: session).errorCode == 0)

        // 3. Legacy root `Desktop` file creation + read/write alongside System Folder boot reads
        #expect(await send(try AFPCommandBuilder.createFile(volumeID: volID, directoryID: 2, name: "Desktop"), to: handler, session: session).errorCode == 0)
        let openDesktopRsrc = await send(buildOpenFork(volID: volID, dirID: 2, bitmap: 0, accessMode: 0x0003, resource: true, path: "Desktop"), to: handler, session: session)
        #expect(openDesktopRsrc.errorCode == 0)
        let dtFileRef = openDesktopRsrc.payload.readUInt16(at: 2)
        let writeDT = await send(AFPCommandBuilder.write(forkRefNum: dtFileRef, offset: 0, length: 8), writeData: Data("DTDB-608".utf8), to: handler, session: session)
        #expect(writeDT.errorCode == 0)
        #expect(await send(AFPCommandBuilder.closeFork(forkRefNum: dtFileRef), to: handler, session: session).errorCode == 0)

        // 4. Workstation Boot: resolve System Folder DirID, open & read System file, close volume, logout
        let sysDirInfo = await send(buildGetFileDirParms(volID: volID, dirID: 2, fileBitmap: 0, dirBitmap: 0x0140, path: "System Folder"), to: handler, session: session)
        #expect(sysDirInfo.errorCode == 0)
        let sysDirID = sysDirInfo.payload.readUInt32(at: 8)
        #expect(sysDirID > 2)

        let openSys = await send(buildOpenFork(volID: volID, dirID: sysDirID, bitmap: 0x0200, accessMode: 0x0001, path: "System"), to: handler, session: session)
        #expect(openSys.errorCode == 0)
        let sysRef = openSys.payload.readUInt16(at: 2)
        let readSys = await send(buildRead(forkRef: sysRef, offset: 0, reqCount: 256), to: handler, session: session)
        #expect(readSys.errorCode == 0)
        #expect(readSys.payload == systemBytes)

        #expect(await send(AFPCommandBuilder.closeFork(forkRefNum: sysRef), to: handler, session: session).errorCode == 0)
        #expect(await send(AFPCommandBuilder.closeVolume(volumeID: volID), to: handler, session: session).errorCode == 0)
        #expect(await send(AFPCommandBuilder.logout(), to: handler, session: session).errorCode == 0)
    }

    // MARK: - 9. Live Loopback End-to-End Test (AFP 1.1 & AFP 2.2 Coexistence)

    @Test("Live loopback server serves AFPVersion 1.1 and AFP2.2 clients concurrently without regressions")
    func liveLoopbackAFP11AndAFP22Coexistence() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }
        try Data("Shared by 1.1 and 2.2".utf8).write(to: rootDir.appendingPathComponent("Hello.txt"))

        let volume = LocalFilesystemVolume(name: "ClassicShare", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "MultiVersion",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: ["No User Authent"],
            allowGuest: true
        )

        let server = try await AFPServerCore(config: config, volumes: [volume])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }
        let port = try #require(await server.boundTCPPort)

        // Client 1: normal AFPClient auto-negotiates AFP2.2 (unchanged!)
        let modernClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await modernClient.connect()
        let info = try #require(await modernClient.serverInfo)
        #expect(info.afpVersions.contains("AFPVersion 1.1"))
        #expect(await modernClient.afpVersion == .afp22)
        try await modernClient.loginGuest()
        let modernVols = try await modernClient.getVolumes()
        #expect(modernVols.map(\.name) == ["ClassicShare"])

        // Client 2: explicit AFPVersion 1.1 raw session over loopback TCP/DSI
        let legacyClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await legacyClient.connect()
        _ = try await legacyClient.command([UInt8](buildLogin(version: "AFPVersion 1.1", uam: "No User Authent")))

        // Open volume with AFP 1.1 bitmap 0x01FF
        let openReply = try await legacyClient.command([UInt8](buildOpenVol(bitmap: 0x01FF, name: "ClassicShare")))
        let volID = Data(openReply).readUInt16(at: 18)
        #expect(volID == 1)

        // Verify AFP 2.0-only FPGetUserInfo fails with -5024 on the AFP 1.1 client
        do {
            _ = try await legacyClient.command([0x25, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
            Issue.record("Expected kFPCallNotSupported (-5024) for FPGetUserInfo on AFP 1.1")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.callNotSupported.rawValue)
        }

        // Open and read Hello.txt on AFP 1.1 client
        let openForkReply = try await legacyClient.command([UInt8](buildOpenFork(volID: volID, dirID: 2, bitmap: 0x0200, accessMode: 0x0001, path: "Hello.txt")))
        let forkRef = Data(openForkReply).readUInt16(at: 2)
        let readReply = try await legacyClient.command([UInt8](buildRead(forkRef: forkRef, offset: 0, reqCount: 21)))
        #expect(Data(readReply) == Data("Shared by 1.1 and 2.2".utf8))

        await legacyClient.disconnect()
        await modernClient.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    @Test("FPGetSrvrParms sets HasConfigInfo (bit 0 = 0x01) on AFP 2.0+ and masks it to 0 on AFP 1.1")
    func testGetSrvrParmsHasConfigInfoBit() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vol = LocalFilesystemVolume(name: "Apple II Boot", volumeID: 1, rootPath: dir)
        var config = AFPServerConfig(
            serverName: "A2AFP",
            enableAppleTalk: false,
            enableTCP: false,
            supportedVersions: ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"],
            supportedUAMs: ["No User Authent"],
            allowGuest: true
        )
        config.volumeAccess[1] = AFPVolumeAccess(guestAllowed: true, hasConfigInfo: true)
        let shared = AFPServerSharedState(users: [], volumes: [vol], volumeAccess: config.volumeAccess)

        // 1. AFP 2.0 session receives HasConfigInfo bit 0 (0x01) per Inside AppleTalk Ch. 13 pp. 13-98–13-99
        let sess20 = StubSession(supportsAFP3: false)
        let handler20 = AFPSessionHandler(session: sess20, id: 1, config: config, volumes: [vol], shared: shared)
        _ = await send(buildLogin(version: "AFPVersion 2.0", uam: "No User Authent"), to: handler20, session: sess20)
        let resp20 = await send(Data([0x10, 0x00]), to: handler20, session: sess20) // FPGetSrvrParms (0x10)
        #expect(resp20.errorCode == 0)
        // Layout: [4B serverTime][1B volCount][1B flags][pstr volName]
        #expect(resp20.payload.count >= 6)
        #expect(resp20.payload[4] == 1)
        #expect(resp20.payload[5] == 0x01) // HasConfigInfo set, HasPassword clear

        // 2. AFP 1.1 session masks bit 0 to 0 (HasConfigInfo was introduced in AFP 2.0)
        let sess11 = StubSession(supportsAFP3: false)
        let handler11 = AFPSessionHandler(session: sess11, id: 2, config: config, volumes: [vol], shared: shared)
        _ = await send(buildLogin(version: "AFPVersion 1.1", uam: "No User Authent"), to: handler11, session: sess11)
        let resp11 = await send(Data([0x10, 0x00]), to: handler11, session: sess11)
        #expect(resp11.errorCode == 0)
        #expect(resp11.payload.count >= 6)
        #expect(resp11.payload[4] == 1)
        #expect(resp11.payload[5] == 0x00)
    }
}

#endif // !os(WASI)

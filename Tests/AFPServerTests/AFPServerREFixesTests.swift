// AFPServerREFixesTests.swift
// AFPServerTests
//
// End-to-end TCP/DSI loopback and unit tests for Workstream 06 (`06-afp-appleshare`)
// server fixes & features:
// - Server-side `DHCAST128` UAM (including >8-char passwords)
// - Full Client + Server `FPChangePassword` (`0x24`, #91) across Cleartext, Randnum,
//   2-Way rejection (`-5002`) + fallback, DHCAST128 2-round-trip `0x24`, policy errors,
//   and forced expired/needs-change login flow (`-5042`/`-5045`/`-5041`)
// - Authentic ASIP 6.2.0 shutdown cadence, rounding, `cancelShutdown()` (`0x8FFF`),
//   login blocking at <=5m (`-5027`), and targeted user disconnect (`0x9xxx` + `0x8FFF` cancel)
// - `FPGetSrvrInfo` `supportsServerSignature` & `supportsChangePassword` flag hygiene
// - Authentic ASIP 6.2.0 MacRoman `FastRelString` in volumes, users, and Desktop DB
// - Desktop DB limits (`FPAddIcon` `1 <= size <= 1024`, `FPGetIcon` `length <= 32767`,
//   `FPGetAPPL` signed index) + client Desktop DB calls
// - Per-IP DSI login throttle isolation & `loginFailures = 0` reset on login

#if !os(WASI)

import Testing
import TestSupport
import Foundation
@testable import AFPServer
@testable import AFPProtocol
import ClassicMacFormats
import Utilities

@Suite("Workstream 06 AFP/AppleShare RE Fixes (Server & Loopback)")
struct AFPServerREFixesTests {

    // MARK: - Server-Side DHCAST128 UAM

    @Test("Loopback TCP/DSI DHCAST128 login authenticates long >8-char passwords and rejects wrong password")
    func serverDHCAST128Loopback() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "DHXShare", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "DHX Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: ["DHCAST128"],
            allowGuest: false,
            users: [AFPServerUser(username: "classic", password: "LongClassicMacPassword!2026")]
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

        // Wrong password rejected with kFPUserNotAuth (-5023)
        let badClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await badClient.connect()
        do {
            try await badClient.login(username: "classic", password: "LongClassicMacPassword!WRONG")
            Issue.record("Expected DHCAST128 wrong password to fail")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.userNotAuth.rawValue)
        }
        await badClient.disconnect()

        // Correct 27-char password succeeds over DHCAST128
        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        #expect(await client.supportedUAMs == ["DHCAST128"])
        try await client.login(username: "classic", password: "LongClassicMacPassword!2026")
        let vols = try await client.getVolumes()
        #expect(vols.map(\.name) == ["DHXShare"])
        await client.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    // MARK: - FPChangePassword (0x24, #91) All UAMs & Policies

    @Test("FPChangePassword loopback across Cleartext, Randnum, 2-Way rejection (-5002), and DHCAST128 2-RT 0x24")
    func fpChangePasswordAllUAMsLoopback() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = InMemoryAFPUserStore(users: [
            AFPServerUser(username: "alice", password: "pass1"),
            AFPServerUser(username: "locked", password: "pass1", canChangePassword: false),
            AFPServerUser(username: "short", password: "ab", canChangePassword: false),
        ])
        let volume = LocalFilesystemVolume(name: "UsersVol", volumeID: 1, rootPath: rootDir)
        var config = AFPServerConfig(
            serverName: "ChgPwd Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: false,
            userStore: store,
            minimumPasswordLength: 4,
            disallowSamePassword: true
        )
        config.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: AFPServerUAM.allNames)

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

        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        #expect(await client.supportsChangePassword == true)
        try await client.login(username: "alice", password: "pass1")

        // 1. Raw "2-Way Randnum exchange" on wire MUST be rejected with kFPBadUAM (-5002)
        let badTwoWay = AFPWire.changePassword(
            uam: "2-Way Randnum exchange",
            user: Array("alice".utf8),
            userAuthInfo: [UInt8](repeating: 0, count: 16)
        )
        do {
            _ = try await client.command(badTwoWay)
            Issue.record("Expected 2-Way Randnum FPChangePassword to fail with -5002")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.badUAM.rawValue)
        }

        // 2. Policy errors: same password (-5040) and too short (-5041)
        do {
            try await client.changePassword(username: "alice", oldPassword: "pass1", newPassword: "pass1", uam: "Cleartxt Passwrd")
            Issue.record("Expected kFPPwdSameErr (-5040)")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.pwdSameErr.rawValue)
        }
        do {
            try await client.changePassword(username: "alice", oldPassword: "pass1", newPassword: "ab", uam: "Cleartxt Passwrd")
            Issue.record("Expected kFPPwdTooShortErr (-5041)")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.pwdTooShortErr.rawValue)
        }

        // 3. Cleartext password change: pass1 -> pass2
        try await client.changePassword(username: "alice", oldPassword: "pass1", newPassword: "pass2", uam: "Cleartxt Passwrd")

        // 4. Randnum (unshifted DES) password change via 2-Way fallback: pass2 -> pass3
        try await client.changePassword(username: "alice", oldPassword: "pass2", newPassword: "pass3", uam: "2-Way Randnum exchange")

        // 5. DHCAST128 2-round-trip 0x24 password change with >8-char password: pass3 -> LongDHXPassword2026!
        try await client.changePassword(username: "alice", oldPassword: "pass3", newPassword: "LongDHXPassword2026!", uam: "DHCAST128")
        await client.disconnect()

        // Verify old password fails and new 20-char password succeeds on fresh login!
        let verifyClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await verifyClient.connect()
        do {
            try await verifyClient.login(username: "alice", password: "pass3")
            Issue.record("Expected old password pass3 to fail")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.userNotAuth.rawValue)
        }
        try await verifyClient.login(username: "alice", password: "LongDHXPassword2026!")
        await verifyClient.disconnect()

        // Too short, but this user could not change it: no demand for a new password.
        let shortClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await shortClient.connect()
        try await shortClient.login(username: "short", password: "ab")
        await shortClient.disconnect()

        // 6. User with canChangePassword = false gets kFPAccessDenied (-5000)
        let lockedClient = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await lockedClient.connect()
        try await lockedClient.login(username: "locked", password: "pass1")
        do {
            try await lockedClient.changePassword(username: "locked", oldPassword: "pass1", newPassword: "pass2")
            Issue.record("Expected kFPAccessDenied (-5000)")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.accessDenied.rawValue)
        }
        await lockedClient.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    @Test("Forced expired-password login (-5042) restricts commands to FPChangePassword/FPLogout until password changed")
    func forcedExpiredPasswordFlow() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let store = InMemoryAFPUserStore(users: [
            AFPServerUser(username: "expuser", password: "oldpwd", passwordExpired: true)
        ])
        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "ExpiredPwd Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: ["DHCAST128", "Randnum Exchange"],
            allowGuest: false,
            userStore: store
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

        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        do {
            try await client.login(username: "expuser", password: "oldpwd")
            Issue.record("Expected kFPPwdExpiredErr (-5042)")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.pwdExpiredErr.rawValue)
        }
        #expect(await client.requiresPasswordChange == true)

        // Commands other than FPChangePassword/FPLogout must return kFPParamErr (-5019) per AFP 2.1 p. 9
        do {
            _ = try await client.command(AFPWire.getServerParams())
            Issue.record("Expected kFPParamErr (-5019) during restricted password-change state")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.paramErr.rawValue)
        }

        // Changing password unlocks the session cleanly!
        try await client.changePassword(username: "expuser", oldPassword: "oldpwd", newPassword: "brandnewpassword")
        #expect(await client.requiresPasswordChange == false)
        let vols = try await client.getVolumes()
        #expect(vols.map(\.name) == ["Vol"])
        await client.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    @Test("Read-only config.users does NOT advertise supportsChangePassword and rejects FPChangePassword with -5024")
    func readOnlyUsersRejectsChangePassword() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "ROUsers", volumeID: 1, rootPath: rootDir)
        var config = AFPServerConfig(
            serverName: "ReadOnly Users",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: ["Cleartxt Passwrd"],
            serverFlags: AFPServerFlags.supportsCopyFile | AFPServerFlags.supportsChangePassword,
            allowGuest: false,
            users: [AFPServerUser(username: "bob", password: "secret")]
        )
        config.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: AFPServerUAM.allNames)

        let server = try await AFPServerCore(config: config, volumes: [volume])
        #expect(server.advertisedFlags & AFPServerFlags.supportsChangePassword == 0)

        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }
        let port = try #require(await server.boundTCPPort)

        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        #expect(await client.supportsChangePassword == false)
        try await client.login(username: "bob", password: "secret", allowCleartext: true)
        do {
            try await client.changePassword(username: "bob", oldPassword: "secret", newPassword: "newpass")
            Issue.record("Expected kFPCallNotSupported (-5024)")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.callNotSupported.rawValue)
        }
        await client.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    // MARK: - ASIP 6.2.0 Shutdown Cadence, Cancel & Targeted Disconnect

    @Test("ASIP 6.2.0 shutdown countdown cadence schedule and AppleShare 4.0.2 rounding")
    func shutdownCadenceSchedule() {
        #expect(AFPAttention.shutdownCadenceSchedule(startingMinutes: 135) == [135, 120, 60, 50, 40, 30, 20, 10, 5, 2, 1, 0])
        #expect(AFPAttention.shutdownCadenceSchedule(startingMinutes: 60) == [60, 50, 40, 30, 20, 10, 5, 2, 1, 0])
        #expect(AFPAttention.shutdownCadenceSchedule(startingMinutes: 10) == [10, 5, 2, 1, 0])
        #expect(AFPAttention.shutdownCadenceSchedule(startingMinutes: 5) == [5, 2, 1, 0])
        #expect(AFPAttention.shutdownCadenceSchedule(startingMinutes: 0) == [0])
        #expect(AFPAttention.cancelShutdown(withMessage: false) == 0x8FFF)
        #expect(AFPAttention.cancelShutdown(withMessage: true) == 0xAFFF)
        #expect(AFPAttention.disconnect(minutes: 5, withMessage: false) == 0x9005)
        #expect(AFPAttention.disconnect(minutes: 5, withMessage: true) == 0xB005)
    }

    @Test("Graceful shutdown <=5m blocks new logins (-5027) and cancelShutdown() sends 0x8FFF and restores logins")
    func shutdownCancelAndTargetedUserDisconnectLoopback() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "ShutVol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "Shut Server",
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

        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        let events = await client.serverEvents()
        var iter = events.makeAsyncIterator()
        try await client.connect()
        try await client.loginGuest()

        // 1. Start a 3-minute shutdown (<= 5m blocks new logins with -5027!)
        let stopTask = Task { await server.stop(grace: .seconds(180), message: "Planned reboot") }
        let warnNotice = await iter.next()
        #expect(warnNotice?.kind == .shutdownWarning(minutes: 3, isUserDisconnect: false, message: "Planned reboot"))

        // New client login MUST be refused with kFPServerGoingDown (-5027)
        let blocked = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await blocked.connect()
        do {
            try await blocked.loginGuest()
            Issue.record("Expected kFPServerGoingDown (-5027) during <=5m shutdown countdown")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.serverGoingDown.rawValue)
        }
        await blocked.disconnect()

        // 2. Cancel shutdown -> sends 0x8FFF, stopTask finishes without stopping server, logins work again!
        let cancelledAck = await server.cancelShutdown()
        #expect(cancelledAck == 1)
        await stopTask.value
        let cancelNotice = await iter.next()
        #expect(cancelNotice?.kind == .shutdownCancelled(isUserDisconnect: false, message: nil))

        let allowed = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await allowed.connect()
        try await allowed.loginGuest()
        await allowed.disconnect()

        // 3. Targeted user disconnect (0x9005) + cancelDisconnect (0x8FFF, bit 12 clear -> latched user disconnect!)
        let sessions = await server.sessions()
        let sid = try #require(sessions.first?.id)
        let kickTask = Task { await server.disconnectSession(id: sid, grace: .seconds(300)) }
        let kickWarn = await iter.next()
        #expect(kickWarn?.kind == .shutdownWarning(minutes: 5, isUserDisconnect: true, message: nil))
        let didCancelKick = await server.cancelDisconnect(sessionID: sid)
        #expect(didCancelKick == true)
        #expect(await kickTask.value == false)
        let kickCancel = await iter.next()
        #expect(kickCancel?.kind == .shutdownCancelled(isUserDisconnect: true, message: nil))
        #expect(kickCancel?.attentionCode?.rawValue == 0x8FFF)

        await client.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    @Test("After a cancelled shutdown, start() goes on until the server really stops")
    func cancelledShutdownKeepsRunning() async throws {
        let config = AFPServerConfig(serverName: "Kept", enableAppleTalk: false, enableTCP: false)
        let server = try await AFPServerCore(config: config, volumes: [])
        let (ends, ended) = AsyncStream.makeStream(of: Bool.self)
        let serving = Task {
            try await server.start()
            ended.yield(await server.isStopped)
            ended.finish()
        }
        #expect(await server.waitUntilListening())
        let countdown = Task { await server.stop(grace: .seconds(180)) }
        while await !server.isGoingDown { try await Task.sleep(for: .milliseconds(5)) }
        _ = await server.cancelShutdown()
        await countdown.value
        #expect(await !server.isStopped)
        await server.stop()
        // `start()` returned once, and only after the real stop.
        for await wasStopped in ends { #expect(wasStopped) }
        try await serving.value
    }

    // MARK: - FPGetSrvrInfo Signature Flag Hygiene & Desktop DB & Throttle & FastRelString

    @Test("AFPServerCore strips supportsServerSignature and supportsTCP when enableTCP == false")
    func serverFlagsStripSignatureWithoutTCP() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "ATOnly", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "AppleTalk Only",
            enableAppleTalk: false,
            enableTCP: false,
            serverFlags: AFPServerFlags.supportsCopyFile
                | AFPServerFlags.supportsServerMessages
                | AFPServerFlags.supportsServerSignature
                | AFPServerFlags.supportsTCP
        )
        let server = try await AFPServerCore(config: config, volumes: [volume])
        let flags = server.advertisedFlags
        #expect(flags & AFPServerFlags.supportsServerSignature == 0)
        #expect(flags & AFPServerFlags.supportsTCP == 0)
        #expect(flags & AFPServerFlags.supportsCopyFile != 0)
    }

    @Test("Desktop DB enforces ASIP 6.2.0 limits (1 <= iconSize <= 1024, length <= 32767, signed APPL index) and client Desktop DB calls")
    func desktopDBLimitsAndClientCallsLoopback() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "DTVol", volumeID: 1, rootPath: rootDir)
        let config = AFPServerConfig(
            serverName: "DT Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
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

        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        try await client.loginGuest()
        let volID = try await client.openVolume(name: "dtvol") // FastRelString case-insensitive FPOpenVol!
        try await client.createFile(volumeID: volID, directoryID: 2, name: "SimpleText")
        let dtRef = try await client.openDT(volumeID: volID)

        let creator = ClassicMacFormats.FourCharCode("ttxt")
        let fileType = ClassicMacFormats.FourCharCode("APPL")

        // Valid 1024-byte icl8 icon succeeds
        let icl8 = Data(repeating: 0xAA, count: 1024)
        try await client.addIcon(dtRefNum: dtRef, creator: creator, fileType: fileType, iconType: 3, iconTag: 42, bitmap: icl8)
        let fetched = try await client.getIcon(dtRefNum: dtRef, creator: creator, fileType: fileType, iconType: 3)
        #expect(fetched == icl8)

        // FPAddIcon size = 0 -> kFPIconTypeErr (-5030) on server
        let zeroIconCmd = AFPCommandBuilder.addIcon(dtRefNum: dtRef, creator: creator, fileType: fileType, iconType: 1, iconTag: 1, bitmapSize: 0)
        do {
            _ = try await client.writeCommand([UInt8](zeroIconCmd), data: [])
            Issue.record("Expected kFPIconTypeErr (-5030) for 0-byte icon")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.iconTypeErr.rawValue)
        }

        // FPAddIcon size = 1025 -> kFPParamErr (-5019) on server
        let bigIconCmd = AFPCommandBuilder.addIcon(dtRefNum: dtRef, creator: creator, fileType: fileType, iconType: 1, iconTag: 1, bitmapSize: 1025)
        do {
            _ = try await client.writeCommand([UInt8](bigIconCmd), data: [UInt8](repeating: 0x11, count: 1025))
            Issue.record("Expected kFPParamErr (-5019) for 1025-byte icon")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.paramErr.rawValue)
        }

        // FPGetIcon signed negative length (32768 = 0x8000) -> kFPParamErr (-5019)
        let negGetIcon = AFPCommandBuilder.getIcon(dtRefNum: dtRef, creator: creator, fileType: fileType, iconType: 3, length: 0x8000)
        do {
            _ = try await client.command([UInt8](negGetIcon))
            Issue.record("Expected kFPParamErr (-5019) for FPGetIcon length > 32767")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.paramErr.rawValue)
        }

        // FPGetAPPL signed negative index (0x8000) -> kFPItemNotFound (-5012)
        let negGetAPPL = AFPCommandBuilder.getAPPL(dtRefNum: dtRef, creator: creator, applIndex: 0x8000, bitmap: .classicFile)
        do {
            _ = try await client.command([UInt8](negGetAPPL))
            Issue.record("Expected kFPItemNotFound (-5012) for FPGetAPPL negative index")
        } catch let err as AFPError {
            #expect(err.resultCode == AFPResultCode.itemNotFound.rawValue)
        }

        // Client Desktop DB: addAPPL, getAPPL, removeAPPL (case-insensitive via FastRelString), addComment, getComment, removeComment
        try await client.addAPPL(dtRefNum: dtRef, directoryID: 2, creator: creator, applTag: 99, path: "SimpleText")
        let appl = try #require(try await client.getAPPL(dtRefNum: dtRef, creator: creator, index: 0))
        #expect(appl.tag == 99)
        #expect(appl.file.name == "SimpleText")
        try await client.removeAPPL(dtRefNum: dtRef, directoryID: 2, creator: creator, path: "SIMPLETEXT")
        #expect(try await client.getAPPL(dtRefNum: dtRef, creator: creator, index: 0) == nil)

        try await client.addComment(dtRefNum: dtRef, directoryID: 2, path: "SimpleText", comment: "Classic Finder Note")
        #expect(try await client.getComment(dtRefNum: dtRef, directoryID: 2, path: "SimpleText") == "Classic Finder Note")
        try await client.removeComment(dtRefNum: dtRef, directoryID: 2, path: "SimpleText")
        #expect(try await client.getComment(dtRefNum: dtRef, directoryID: 2, path: "SimpleText") == nil)

        try await client.closeDT(dtRefNum: dtRef)
        await client.disconnect()
        await server.stop()
        serverTask.cancel()
    }

    @Test("LocalFilesystemVolume uses MacRoman FastRelString (0xCA NBSP == 0x20 Space, Table D-2 folding)")
    func localVolumeFastRelStringLookup() async throws {
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "Caf\u{00E9} Disk", volumeID: 1, rootPath: rootDir)
        try await volume.createFile(directoryID: 2, name: "My File.txt")

        // NBSP (0xCA / \u{00A0}) matches ASCII Space (0x20) and returns the same nodeID!
        let infoSpace = try await volume.getFileDirParams(directoryID: 2, path: "My File.txt")
        let infoNBSP = try await volume.getFileDirParams(directoryID: 2, path: "My\u{00A0}File.txt")
        #expect(infoSpace.nodeID == infoNBSP.nodeID)

        // Root volume name matches via FastRelString (Table D-2 é/É + NBSP/Space)
        let rootInfo = try await volume.getFileDirParams(directoryID: 2, path: "CAF\u{00C9}\u{00A0}DISK")
        #expect(rootInfo.nodeID == 2)
    }

    @Test("LoginThrottle isolates distinct TCP client IPs and successful login resets per-session loginFailures")
    func loginThrottlePerIPIsolationAndResetOnLogin() async throws {
        // 1. Throttle isolates distinct TCP client keys
        let throttle = LoginThrottle()
        for _ in 0..<LoginThrottle.maxFailuresPerClient {
            throttle.failed("tcp:10.0.0.1")
        }
        #expect(throttle.isLockedOut("tcp:10.0.0.1") == true)
        #expect(throttle.isLockedOut("tcp:10.0.0.2") == false)

        // 2. Per-session loginFailures resets to 0 on successful login
        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "ThrottleVol", volumeID: 1, rootPath: rootDir)
        var config = AFPServerConfig(
            serverName: "Throttle Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedUAMs: ["Cleartxt Passwrd"],
            allowGuest: false,
            users: [AFPServerUser(username: "alice", password: "correct")]
        )
        config.transportUAMPolicy = AFPTransportUAMPolicy(tcpUAMs: AFPServerUAM.allNames)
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

        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: port))
        try await client.connect()
        // 4 failed logins (< max 5), then 1 valid login resets loginFailures = 0
        for _ in 0..<4 {
            do {
                try await client.login(username: "alice", password: "wrong", allowCleartext: true)
                Issue.record("Expected failure")
            } catch let err as AFPError {
                #expect(err.resultCode == AFPResultCode.userNotAuth.rawValue)
            }
        }
        try await client.login(username: "alice", password: "correct", allowCleartext: true)
        _ = try await client.command(AFPWire.logout())
        // If loginFailures was NOT reset, the 1st failure after logout (total 5) would trigger lockout (-5019) on the 2nd;
        // because loginFailures reset to 0, we can fail 4 more times and STILL log in with the correct password!
        for _ in 0..<4 {
            do {
                try await client.login(username: "alice", password: "wrong", allowCleartext: true)
                Issue.record("Expected failure")
            } catch let err as AFPError {
                #expect(err.resultCode == AFPResultCode.userNotAuth.rawValue)
            }
        }
        try await client.login(username: "alice", password: "correct", allowCleartext: true)
        await client.disconnect()

        await server.stop()
        serverTask.cancel()
    }

    @Test("FPRead and FPWrite safely decode odd-aligned Data slices without UnsafeRawPointer misalignment")
    func fpReadWriteUnalignedDataSlices() async throws {
        struct StubSession: AFPServerSession {
            let sessionID: UInt8 = 1
            let clientDescription = "stub"
            func receiveCommand() async throws -> AFPIncomingCommand { throw CancellationError() }
            func sendResponse(_ response: AFPServerResponse) async throws {}
            func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
            func sendAttention(_ flags: UInt16) async throws {}
            func close() async {}
        }

        let rootDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let volume = LocalFilesystemVolume(name: "AlignVol", volumeID: 1, rootPath: rootDir)
        let handler = AFPSessionHandler(session: StubSession(), serverName: "AlignServer", volumes: [volume],
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])

        // Guest login
        let loginResp = await handler.handleLogin(
            Data(AFPWire.login(version: "AFP2.2", uam: "No User Authent", user: nil, password: nil))
        )
        #expect(loginResp.errorCode == 0)

        // Open volume
        let openVolResp = await handler.handleOpenVol(
            Data(AFPWire.openVolume(name: Array("AlignVol".utf8), password: nil))
        )
        #expect(openVolResp.errorCode == 0)
        let openedVol = try AFPWire.parseOpenVolume(Array(openVolResp.payload))
        let volID = openedVol.volumeID

        // Create file & open data fork
        let fileName = Array("slice.bin".utf8)
        let createResp = await handler.handleCreateFile(
            Data(AFPWire.createFile(volume: volID, directory: 2, name: fileName))
        )
        #expect(createResp.errorCode == 0)
        let openForkResp = await handler.handleOpenFork(
            Data(AFPWire.openFork(volume: volID, directory: 2, name: fileName, resource: false, accessMode: 0x0003))
        )
        #expect(openForkResp.errorCode == 0)
        let openedFork = try AFPWire.parseOpenFork(Array(openForkResp.payload), resource: false)
        let forkRef = openedFork.fork

        // Build FPWrite and FPRead payloads inside odd-offset Data slices (startIndex == 1 and 3)
        let writeBody = Data("HelloUnalignedAFP!".utf8)
        let rawWriteCmd = Data(AFPWire.write(fork: forkRef, offset: 0, count: Int32(writeBody.count)))
        let oddWriteSlice = Data([0xEE]) + rawWriteCmd
        let writePayload = oddWriteSlice.dropFirst(1)
        #expect(writePayload.startIndex == 1)

        let writeResp = await handler.handleWrite(writePayload, writeData: writeBody)
        #expect(writeResp.errorCode == 0)
        #expect(writeResp.payload.readInt32(at: 0) == Int32(writeBody.count))

        let rawReadCmd = Data(AFPWire.read(fork: forkRef, offset: 5, count: 9))
        let oddReadSlice = Data([0xAA, 0xBB, 0xCC]) + rawReadCmd
        let readPayload = oddReadSlice.dropFirst(3)
        #expect(readPayload.startIndex == 3)

        let readResp = await handler.handleRead(readPayload)
        #expect(readResp.errorCode == 0)
        #expect(readResp.payload == Data("Unaligned".utf8))
    }
}

#endif // !os(WASI)
